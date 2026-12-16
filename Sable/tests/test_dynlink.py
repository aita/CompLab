"""Dynamic linking (appendix B §2): the linker's -shared and dynamic outputs, ld-sable.so, and
every example run both ways. The runs need qemu-riscv64; the readelf/objdump checks need GNU binutils."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

from sable.asm import LinkError, assemble, link
from sable.asm.dynamic import Dynamic, elf_hash, nbucket_for, read_shared
from sable.compiler import (Options, compile_program, compile_source, link_dynamic, link_own, run_exe,
                            runtime_object, shared_runtime)

ROOT = Path(__file__).resolve().parent.parent
EX = ROOT / "examples"
QEMU = shutil.which("qemu-riscv64") is not None
READELF = shutil.which("riscv64-linux-gnu-readelf") or shutil.which("readelf")
OBJDUMP = shutil.which("riscv64-linux-gnu-objdump")
GNU_LD = shutil.which("riscv64-linux-gnu-ld") is not None and shutil.which("riscv64-linux-gnu-as") is not None
needs_qemu = pytest.mark.skipif(not QEMU, reason="no qemu-riscv64")


def expected(src: Path) -> tuple[bytes, int]:
    code = src.with_suffix(".code")
    return src.with_suffix(".out").read_bytes(), int(code.read_text()) if code.exists() else 0


def stdin_of(src: Path) -> bytes:
    return src.with_suffix(".in").read_bytes() if src.with_suffix(".in").exists() else b""


def run(exe: Path, stdin: bytes = b"") -> tuple[bytes, bytes, int]:
    p = subprocess.run(["qemu-riscv64", str(exe)], input=stdin, capture_output=True, timeout=60)
    return p.stdout, p.stderr, p.returncode


# ------------------------------------------------------------------ examples

@needs_qemu
@pytest.mark.parametrize("src", sorted(EX.glob("*.pas")), ids=lambda p: p.stem)
def test_example_dynamic_same_as_static(src: Path, tmp_path: Path) -> None:
    out = compile_source(src.read_text(), Options())
    static = tmp_path / "static"
    static.write_bytes(link_own(out.program))
    static.chmod(0o755)
    exe = tmp_path / "dyn" / src.stem
    exe.parent.mkdir()
    written = link_dynamic(out.program, exe)
    assert {p.name for p in written} == {src.stem, "libsablert.so", "ld-sable.so"}
    stdin = stdin_of(src)
    assert run_exe(exe, stdin) == run_exe(static, stdin) == expected(src)


def unit_programs() -> list[Path]:
    """The programs (not the units) in examples/units/."""
    return sorted(p for p in (EX / "units").glob("*.pas") if strip_comments(p.read_text()).lower().startswith("program"))


def strip_comments(text: str) -> str:
    out, depth = [], 0
    for c in text:
        depth += c == "{"
        if depth == 0:
            out.append(c)
        depth -= c == "}" and depth > 0
    return "".join(out).lstrip()


@needs_qemu
@pytest.mark.parametrize("src", unit_programs(), ids=lambda p: p.stem)
def test_units_example_dynamic_same_as_static(src: Path, tmp_path: Path) -> None:
    from sable.compiler import link_units
    parts = compile_program(src, Options())
    static = tmp_path / "static"
    static.write_bytes(link_units([o.program for _, o in parts]))
    static.chmod(0o755)
    exe = tmp_path / "dyn" / src.stem
    exe.parent.mkdir()
    (prog, pout), units = parts[0], parts[1:]
    written = link_dynamic(pout.program, exe, prog.uses, [(p.name, o.program, p.uses) for p, o in units])
    assert {f"lib{p.name.lower()}.so" for p, _ in units} <= {w.name for w in written}
    stdin = stdin_of(src)
    got = run_exe(exe, stdin)
    assert got == run_exe(static, stdin)
    if src.with_suffix(".out").exists():
        assert got == expected(src)


@needs_qemu
def test_unit_with_reals_dynamic(tmp_path: Path) -> None:
    """A unit that uses Real needs libsysreal.so, so SysReal comes before the
    units that use it (the property test of units found this)."""
    (tmp_path / "half.pas").write_text(
        "unit Half;\ninterface\nfunction H(x: Real): Real;\nimplementation\n"
        "function H(x: Real): Real;\nbegin\n  H := x / 2\nend;\nend.\n")
    src = tmp_path / "p.pas"
    src.write_text("program P;\nuses Half;\nbegin\n  WriteLn(H(3.0):0:2, ' ', Sqrt(H(8.0)):0:1)\nend.\n")
    parts = compile_program(src, Options())
    (prog, pout), units = parts[0], parts[1:]
    exe = tmp_path / "dyn" / "p"
    exe.parent.mkdir()
    written = link_dynamic(pout.program, exe, prog.uses, [(p.name, o.program, p.uses) for p, o in units])
    assert {"libhalf.so", "libsysreal.so"} <= {w.name for w in written}
    assert run_exe(exe, b"") == (b"1.50 2.0\n", 0)


# ------------------------------------------------- the files, as readelf sees them

@pytest.fixture(scope="module")
def built(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """queens, dynamically, and a unit library, in one directory."""
    d = tmp_path_factory.mktemp("dyn")
    out = compile_source((EX / "queens.pas").read_text(), Options())
    link_dynamic(out.program, d / "queens")
    units = sorted((EX / "units").glob("*.pas"))
    progs = unit_programs()
    if units and progs:
        parts = compile_program(progs[0], Options())
        (prog, pout), rest = parts[0], parts[1:]
        link_dynamic(pout.program, d / prog.name.lower(), prog.uses, [(p.name, o.program, p.uses) for p, o in rest])
    return d


@pytest.mark.skipif(READELF is None, reason="no readelf")
def test_readelf_reads_every_file_without_warnings(built: Path) -> None:
    assert READELF is not None
    files = [p for p in built.iterdir()]
    assert len(files) >= 4
    for f in files:
        p = subprocess.run([READELF, "-h", "-l", "-S", "-d", "-r", "--dyn-syms", "-s", "-W", str(f)],
                           capture_output=True, text=True)
        assert p.returncode == 0 and p.stderr == "", (f.name, p.stderr)
        assert "warning" not in p.stdout.lower(), f.name


@pytest.mark.skipif(READELF is None, reason="no readelf")
def test_executable_shape(built: Path) -> None:
    assert READELF is not None
    p = subprocess.run([READELF, "-l", "-d", "-W", str(built / "queens")], capture_output=True, text=True).stdout
    kinds = [ln.split()[0] for ln in p.splitlines() if ln.startswith("  ") and ln.split()
             and ln.split()[0] in ("PHDR", "INTERP", "LOAD", "DYNAMIC")]
    assert kinds == ["PHDR", "INTERP", "LOAD", "LOAD", "DYNAMIC"]
    assert f"[Requesting program interpreter: {(built / 'ld-sable.so').resolve()}]" in p
    for tag in ("(NEEDED)             Shared library: [libsablert.so]", "(RUNPATH)            Library runpath: [$ORIGIN]",
                "(HASH)", "(STRTAB)", "(SYMTAB)", "(STRSZ)", "(SYMENT)             24 (bytes)", "(RELA)", "(RELASZ)",
                "(RELAENT)            24 (bytes)", "(JMPREL)", "(PLTRELSZ)", "(PLTREL)             RELA",
                "(FLAGS)              BIND_NOW", "(FLAGS_1)            Flags: NOW"):
        assert tag in p, tag


@pytest.mark.skipif(READELF is None, reason="no readelf")
def test_loader_has_no_relocations(built: Path) -> None:
    assert READELF is not None
    p = subprocess.run([READELF, "-r", "-h", "-l", str(built / "ld-sable.so")], capture_output=True, text=True).stdout
    assert "There are no relocations in this file." in p and "DYN (Shared object file)" in p
    assert "INTERP" not in p and "PHDR" not in p


@pytest.mark.skipif(OBJDUMP is None, reason="no GNU objdump")
def test_objdump_disassembles_and_names_the_plt_stubs(built: Path) -> None:
    assert OBJDUMP is not None
    for f in built.iterdir():
        p = subprocess.run([OBJDUMP, "-d", str(f)], capture_output=True, text=True)
        assert p.returncode == 0 and p.stderr == "", (f.name, p.stderr)
    text = subprocess.run([OBJDUMP, "-d", str(built / "queens")], capture_output=True, text=True).stdout
    stub = text[text.index("<__rt_write_int@plt>:"):].splitlines()[1:5]
    assert [ln.split("\t")[2] for ln in stub] == ["auipc", "ld", "jalr", "nop"]
    assert "# " in stub[1] and "<__rt_write_int>" in stub[1]      # the GOT slot it reads


# ---------------------------------------------------------- hand-written objects

LIB = """
    .text
    .globl answer
    .globl counter
answer:                         # a0 = counter + 41, reading counter through table (RELATIVE)
    la t0, table
    ld t0, 0(t0)
    ld a0, 0(t0)
    addi a0, a0, 41
    ret
    .data
    .p2align 3
counter: .dword 1
table:   .dword counter
"""

MAIN = """
    .text
    .globl sable_main
sable_main:
    addi sp, sp, -16
    sd ra, 8(sp)
    call answer                 # CALL -> PLT
    li a1, 0
    call __rt_write_int
    call __rt_writeln
    la t0, counter              # PCREL -> auipc + ld from the GOT
    li t1, 5
    sd t1, 0(t0)
    la t0, ptr                  # ptr: .dword answer, an R_RISCV_64 in our .data
    ld t0, 0(t0)
    jalr ra, 0(t0)
    li a1, 0
    call __rt_write_int
    call __rt_writeln
    ld ra, 8(sp)
    addi sp, sp, 16
    ret
    .data
    .p2align 3
ptr: .dword answer
"""


def build_lib(d: Path, text: str, name: str = "libans.so") -> bytes:
    rt = read_shared(shared_runtime("libsablert.so"), "libsablert.so")
    data = link([assemble(text)], dyn=Dynamic(shared=True, needed=[rt], soname=name))
    (d / name).write_bytes(data)
    return data


@pytest.fixture
def hand(tmp_path: Path) -> Path:
    """main (MAIN + crt0.s) against libans.so (LIB) and libsablert.so, with ld-sable.so, in tmp_path."""
    (tmp_path / "libsablert.so").write_bytes(shared_runtime("libsablert.so"))
    (tmp_path / "ld-sable.so").write_bytes(shared_runtime("ld-sable.so"))
    lib = read_shared(build_lib(tmp_path, LIB), "libans.so")
    rt = read_shared(shared_runtime("libsablert.so"), "libsablert.so")
    exe = link([assemble(MAIN), runtime_object("crt0.s")],
               dyn=Dynamic(needed=[lib, rt], interp=str(tmp_path / "ld-sable.so")))
    (tmp_path / "main").write_bytes(exe)
    (tmp_path / "main").chmod(0o755)
    return tmp_path


@needs_qemu
def test_got_plt_abs64_and_relative(hand: Path) -> None:
    assert run(hand / "main") == (b"42\n46\n", b"", 0)


@pytest.mark.skipif(READELF is None, reason="no readelf")
def test_dynamic_relocations(hand: Path) -> None:
    assert READELF is not None
    lib = subprocess.run([READELF, "-r", "-W", str(hand / "libans.so")], capture_output=True, text=True).stdout
    assert lib.count("R_RISCV_RELATIVE") == 1 and "R_RISCV_64" not in lib
    exe = subprocess.run([READELF, "-r", "-W", str(hand / "main")], capture_output=True, text=True).stdout
    assert "R_RISCV_64             0000000000000000 counter + 0" in exe       # the GOT slot of la counter
    assert "R_RISCV_64             0000000000000000 answer + 0" in exe        # ptr: .dword answer
    assert "R_RISCV_JUMP_SLOT      0000000000000000 answer + 0" in exe


def test_la_of_another_files_symbol_becomes_a_load() -> None:
    rt = read_shared(shared_runtime("libsablert.so"), "libsablert.so")
    lib = read_shared(link([assemble(LIB)], dyn=Dynamic(shared=True, needed=[rt], soname="libans.so")), "libans.so")
    obj = assemble(MAIN)
    exe = link([obj, runtime_object("crt0.s")], dyn=Dynamic(needed=[lib, rt]))
    text_at = exe.index(obj.sections[".text"][:8])             # sable_main's first instructions
    r = next(r for r in obj.relocs if r.symbol == "counter")
    w2 = int.from_bytes(exe[text_at + r.offset + 4:text_at + r.offset + 8], "little")
    assert w2 & 0x707F == 0x3003 and (w2 >> 7) & 31 == 5 and (w2 >> 15) & 31 == 5    # ld t0, lo(t0)


@needs_qemu
def test_rebuilding_the_library_changes_the_behaviour(hand: Path) -> None:
    before = (hand / "main").read_bytes()
    build_lib(hand, LIB.replace("addi a0, a0, 41", "addi a0, a0, 99"))
    assert (hand / "main").read_bytes() == before
    assert run(hand / "main") == (b"100\n104\n", b"", 0)


@needs_qemu
def test_loader_cannot_open(hand: Path) -> None:
    (hand / "libans.so").unlink()
    assert run(hand / "main") == (b"", b"ld-sable: cannot open libans.so\n", 127)


@needs_qemu
def test_loader_undefined_symbol(hand: Path) -> None:
    build_lib(hand, "    .text\n    .globl other\nother: ret\n    .data\n    .globl counter\ncounter: .dword 0\n")
    assert run(hand / "main") == (b"", b"ld-sable: undefined symbol: answer\n", 127)


@needs_qemu
def test_loader_not_a_shared_object(hand: Path) -> None:
    (hand / "libans.so").write_text("not an ELF file\n")
    assert run(hand / "main") == (b"", b"ld-sable: libans.so: not a RISC-V shared object\n", 127)
    (hand / "libans.so").write_bytes((hand / "main").read_bytes())          # ET_EXEC, not ET_DYN
    assert run(hand / "main")[1:] == (b"ld-sable: libans.so: not a RISC-V shared object\n", 127)


@needs_qemu
def test_runpath_origin_and_rpath(hand: Path) -> None:
    """$ORIGIN is the directory of the object whose DT_RUNPATH it is; -rpath adds directories."""
    sub = hand / "bin"
    sub.mkdir()
    lib = read_shared((hand / "libans.so").read_bytes(), "libans.so")
    rt = read_shared(shared_runtime("libsablert.so"), "libsablert.so")
    exe = link([assemble(MAIN), runtime_object("crt0.s")],
               dyn=Dynamic(needed=[lib, rt], interp=str(hand / "ld-sable.so"), runpath=["$ORIGIN", "$ORIGIN/.."]))
    (sub / "main").write_bytes(exe)
    (sub / "main").chmod(0o755)
    assert run(sub / "main") == (b"42\n46\n", b"", 0)                      # found in bin/..
    # run from another directory, by a relative path: $ORIGIN is still bin/
    p = subprocess.run(["qemu-riscv64", "bin/main"], cwd=hand, capture_output=True, timeout=60)
    assert (p.stdout, p.returncode) == (b"42\n46\n", 0)


@needs_qemu
@pytest.mark.parametrize("entry, path, made", [
    ("$ORIGIN", "/h", "/libx.so"),                  # directly in "/": not "./libx.so"
    ("$ORIGIN", "h", "./libx.so"),                  # no '/': the current directory
    ("$ORIGIN/..", "/a/b/h", "/a/b/../libx.so"),
    ("", "/a/h", "./libx.so"),                      # an empty entry is the current directory
    ("/lib:/usr/lib", "/a/h", "/lib/libx.so"),      # an entry ends at ':'
])
def test_make_path(entry: str, path: str, made: str, tmp_path: Path) -> None:
    """The loader's make_path, alone: its text from ldsable.s, called from a small program
    that writes the path it makes. (Running a whole executable that sits in "/" would need
    a chroot.)"""
    src = (ROOT / "sable" / "runtime" / "ldsable.s").read_text()
    body = src[src.index("make_path:"):src.index("mp_long:")]
    prog = f"""    .globl _start
_start:
    la a0, buf
    la a1, entry
    la a2, path
    la a3, name
    call make_path
    la a1, buf
    mv a2, a1
1:  lbu t0, 0(a2)
    beqz t0, 2f
    addi a2, a2, 1
    j 1b
2:  sub a2, a2, a1
    li a0, 1
    li a7, 64
    ecall
    li a0, 0
    li a7, 93
    ecall
{body}
mp_long:
    li a0, 3
    li a7, 93
    ecall
    .data
str_origin: .asciz "ORIGIN"
entry: .asciz "{entry}"
path: .asciz "{path}"
name: .asciz "libx.so"
    .bss
buf: .zero 512
"""
    exe = tmp_path / "mp"
    exe.write_bytes(link([assemble(prog)]))
    exe.chmod(0o755)
    assert run(exe) == (made.encode(), b"", 0)


@needs_qemu
@pytest.mark.skipif(not GNU_LD, reason="no GNU RISC-V binutils")
def test_loader_reads_a_library_from_gnu_ld(hand: Path) -> None:
    """A .so from GNU ld (--hash-style=sysv) has another layout (file offset != address): the loader
    and its hash function must agree with GNU's."""
    (hand / "lib.s").write_text(LIB)
    subprocess.run(["riscv64-linux-gnu-as", "-march=rv64im", "-o", str(hand / "lib.o"), str(hand / "lib.s")], check=True)
    subprocess.run(["riscv64-linux-gnu-ld", "-shared", "-Bsymbolic", "--hash-style=sysv", "-soname", "libans.so",
                    "-o", str(hand / "libans.so"), str(hand / "lib.o")], check=True)
    assert run(hand / "main") == (b"42\n46\n", b"", 0)


# ------------------------------------------------------------- linker errors, details

def test_link_errors() -> None:
    rt = read_shared(shared_runtime("libsablert.so"), "libsablert.so")
    crt0 = runtime_object("crt0.s")
    with pytest.raises(LinkError, match="undefined symbol nowhere"):
        link([assemble("    .globl sable_main\nsable_main:\n    call nowhere\n"), crt0], dyn=Dynamic(needed=[rt]))
    with pytest.raises(LinkError, match="branch to symbol in another object: __rt_exit"):
        link([assemble("    .globl sable_main\nsable_main:\n    beqz a0, __rt_exit\n"), crt0], dyn=Dynamic(needed=[rt]))
    with pytest.raises(LinkError, match="not writable"):
        link([assemble("    .section .rodata\nx: .dword x\n")], dyn=Dynamic(shared=True))
    # a shared library may leave symbols undefined: the loader looks for them
    link([assemble("    .globl f\nf:\n    tail g\n")], dyn=Dynamic(shared=True))


def test_shared_library_binds_its_own_symbols() -> None:
    """A call to an exported symbol of the same library is direct (as -Bsymbolic), not through the PLT."""
    so = link([assemble("    .globl f\n    .globl g\nf:\n    call g\n    ret\ng:\n    ret\n")],
              dyn=Dynamic(shared=True, soname="libfg.so"))
    lib = read_shared(so, "x.so")
    assert lib.soname == "libfg.so" and lib.defines == {"f", "g"}
    assert b"\x17\x0e" not in so          # no auipc t3: no PLT stub


def test_elf_hash() -> None:
    assert elf_hash(b"") == 0
    assert elf_hash(b"printf") == 0x077905A6           # the SysV ABI's own function
    assert elf_hash(b"__rt_write_int") == elf_hash(b"__rt_write_int") < 1 << 32
    assert [nbucket_for(n) for n in (1, 2, 3, 4, 8, 14, 37)] == [2, 2, 3, 5, 11, 17, 37]


@needs_qemu
def test_cli(tmp_path: Path) -> None:
    import sys
    src = tmp_path / "gcd.pas"
    src.write_text((EX / "gcd.pas").read_text())
    p = subprocess.run([sys.executable, "-m", "sable", str(src), "--exe", str(tmp_path / "gcd"), "--dynamic", "--run"],
                       capture_output=True, cwd=ROOT, timeout=120)
    assert (p.stdout, p.returncode) == (expected(EX / "gcd.pas")[0], 0)
    assert {"gcd", "libsablert.so", "ld-sable.so"} <= {f.name for f in tmp_path.iterdir()}
    # elsewhere, with another loader path: ld-sable.so is not written
    other = tmp_path / "other"
    other.mkdir()
    p = subprocess.run([sys.executable, "-m", "sable", str(src), "--exe", str(other / "gcd"), "--dynamic",
                        "--dynamic-linker", str(tmp_path / "ld-sable.so"), "-rpath", "/nowhere", "--run"],
                       capture_output=True, cwd=ROOT, timeout=120)
    assert (p.stdout, p.returncode) == (expected(EX / "gcd.pas")[0], 0)
    assert not (other / "ld-sable.so").exists()
    # sable.asm by hand
    (tmp_path / "m.s").write_text(MAIN)
    (tmp_path / "l.s").write_text(LIB)
    asm = [sys.executable, "-m", "sable.asm"]
    rt = str(ROOT / "sable" / "runtime")
    subprocess.run(asm + ["--shared", "l.s", "libsablert.so", "-o", "libans.so"], cwd=tmp_path, check=True,
                   env={"PYTHONPATH": str(ROOT)})
    subprocess.run(asm + ["--dynamic", "--dynamic-linker", str(tmp_path / "ld-sable.so"), "m.s", f"{rt}/crt0.s",
                          "libans.so", "libsablert.so", "-o", "m"], cwd=tmp_path, check=True,
                   env={"PYTHONPATH": str(ROOT)})
    assert run(tmp_path / "m") == (b"42\n46\n", b"", 0)


def test_unit_named_sablert_is_refused(tmp_path: Path) -> None:
    """lib<unit>.so of a unit named Sablert would be the run-time library."""
    import sys
    (tmp_path / "sablert.pas").write_text("unit Sablert; interface const Y = 1; implementation end.")
    (tmp_path / "p.pas").write_text("program P; uses Sablert; begin WriteLn(Sablert.Y) end.")
    p = subprocess.run([sys.executable, "-m", "sable", "p.pas", "--dynamic", "--exe", "p"], capture_output=True,
                       text=True, cwd=tmp_path, env={"PYTHONPATH": str(ROOT)}, timeout=120)
    assert p.returncode == 4
    assert p.stderr == "sable: unit Sablert would be libsablert.so, the run-time library: rename the unit\n"
    assert not (tmp_path / "libsablert.so").exists()
