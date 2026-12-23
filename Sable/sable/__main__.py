"""python -m sable prog.pas [-o prog.s] [options]

A program that uses units is compiled with every unit it uses: one .s per
unit next to the program's, linked statically by --exe and --run.
``-c`` compiles the file alone, a unit or a program, to one .s.

The command line of the whole compiler (doc/00-pipeline.md). Entry point:
``main``; the compiler itself is compiler.py.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING

from .compiler import (STAGES, Options, Output, checker, compile_module, link, link_dynamic, link_many, link_own,
                       link_units, run_exe)
from .source import CompileError, read_source

if TYPE_CHECKING:
    from . import quad as Q
    from .driver import Part
    from .target import Target


def argument_parser() -> argparse.ArgumentParser:
    """The command line's options."""
    ap = argparse.ArgumentParser(prog="sable", description="A Turbo-Pascal-like language to RISC-V (RV64IM), "
                                 "AArch64 and x86-64.")
    ap.add_argument("source", nargs="?", help="a .pas program, or Quad IR as .json (from --emit-quad)")
    ap.add_argument("-o", dest="output", help="write assembly here (default: next to the source, .s)")
    ap.add_argument("-c", dest="compile_only", action="store_true",
                    help="compile this file alone (a unit, or a program without its units) to assembly")
    ap.add_argument("-I", dest="include", action="append", default=[], metavar="DIR",
                    help="look for units here too, after the source's directory")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("-O", dest="optimize", action="store_true", default=True, help="SSA optimisations (default)")
    g.add_argument("-O0", dest="optimize", action="store_false", help="no SSA, no optimisation")
    ap.add_argument("--regalloc", choices=["irc", "naive"], default="irc")
    ap.add_argument("--target", choices=["riscv64", "aarch64", "x86_64"], default="riscv64",
                    help="the machine to compile for (default riscv64)")
    ap.add_argument("--k", type=int, default=None,
                    help="number of registers the allocator may use (9..25 on riscv64, 9..27 on aarch64, "
                         "9..14 on x86_64; default: all of them)")
    ap.add_argument("--dump", default="", help="comma-separated stages to print: " + ",".join(STAGES))
    ap.add_argument("--stats", action="store_true", help="print what the passes did")
    ap.add_argument("--viz", metavar="HTML", help="write a self-contained page that replays the algorithms")
    ap.add_argument("--cert", metavar="JSON", help="write the certificate for the Lean checker")
    ap.add_argument("--verify", action="store_true", help="check the certificate with the Lean checker")
    ap.add_argument("--run", action="store_true",
                    help="assemble, link and run (under qemu-riscv64, qemu-aarch64, or directly on an x86-64 host)")
    ap.add_argument("--exe", metavar="FILE", help="write an executable (with Sable's own assembler and linker)")
    ap.add_argument("--toolchain", choices=["sable", "gnu"], default="sable",
                    help="assembler and linker for --exe and --run: Sable's own (default) or GNU as/ld")
    ap.add_argument("--dynamic", action="store_true",
                    help="link dynamically: lib<unit>.so per unit, libsablert.so and ld-sable.so beside the executable")
    ap.add_argument("--dynamic-linker", metavar="PATH",
                    help="PT_INTERP with --dynamic (default: the ld-sable.so written beside the executable)")
    ap.add_argument("-rpath", dest="rpath", action="append", default=[], metavar="DIR",
                    help="with --dynamic, add DIR to DT_RUNPATH (after $ORIGIN)")
    ap.add_argument("--interp", action="store_true", help="run the Quad IR in the interpreter instead")
    ap.add_argument("--emit-quad", metavar="JSON", help="write the Quad IR, as lowered, as JSON (lean/QUAD.md)")
    ap.add_argument("--serve", action="store_true", help="serve the visualiser with an editor (source is optional)")
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("--skip", default="", metavar="PASSES", help="leave these -O passes out (see --list-passes)")
    ap.add_argument("--list-passes", action="store_true", help="list the -O passes, in the order they run")
    return ap


def main(argv: list[str] | None = None) -> int:
    """Run the command line; returns the exit code."""
    ap = argument_parser()
    a = ap.parse_args(argv)
    from .target import get as get_target
    tg = get_target(a.target)
    check_arguments(ap, a, tg)
    if a.serve:
        from .viz.server import serve
        return serve(Path(a.source) if a.source else None, a.port)
    if a.list_passes:
        print(list_passes(), end="")
        return 0
    if a.source is None:
        ap.error("a source file is required")
    if a.compile_only and (a.run or a.exe or a.interp):
        ap.error("-c compiles to assembly only")
    if a.dynamic and a.toolchain == "gnu":
        ap.error("--dynamic needs Sable's own linker (--toolchain sable)")

    src = Path(a.source)
    text = read_text(src)
    if text is None:
        return 1
    dumps = {s for s in a.dump.split(",") if s}
    bad = dumps - set(STAGES)
    if bad:
        ap.error(f"unknown stage(s) {', '.join(sorted(bad))}")
    skip = [p for p in a.skip.split(",") if p]
    from .pipeline import NAMES
    unknown = [p for p in skip if p not in NAMES]
    if unknown:
        ap.error(f"unknown pass(es) {', '.join(unknown)}")
    a.skip = frozenset(skip)

    compiled = compile_file(ap, a, src, text, dumps)
    if isinstance(compiled, int):
        return compiled
    parts, alone, outs = compiled
    print_dumps(dumps, outs, a.stats)
    asm_path = write_assembly(a, src, text, parts, alone, outs)
    code = write_certificate(a, outs)
    if code != 0:
        return code

    exe_path = Path(a.exe) if a.exe else None
    if a.run and exe_path is None:
        exe_path = asm_path.with_suffix("") if asm_path.suffix else asm_path.with_suffix(".exe")
    if exe_path is not None:
        code = write_executable(a, tg, exe_path, parts, outs)
        if code != 0:
            return code
    if a.run:
        assert exe_path is not None
        return run_program(a.target, tg, exe_path)
    return 0


def check_arguments(ap: argparse.ArgumentParser, a: argparse.Namespace, tg: Target) -> None:
    """Fill in --k, and stop at what the target cannot do."""
    if a.k is None:
        a.k = tg.kmax
    if not tg.kmin <= a.k <= tg.kmax:
        ap.error(tg.k_error())
    if a.target != "riscv64":
        if a.dynamic:
            ap.error("--dynamic is RISC-V only (ld-sable.so is RISC-V code)")
        if a.serve:
            ap.error("--serve is RISC-V only")


def read_text(src: Path) -> str | None:
    """The source file's text; None, with the reason on stderr, if it cannot be read."""
    try:
        return read_source(src)
    except OSError as e:
        print(f"sable: cannot read {src}: {e.strerror}", file=sys.stderr)
        return None
    except UnicodeDecodeError:
        print(f"sable: cannot read {src}: not a UTF-8 text file", file=sys.stderr)
        return None


def compile_file(ap: argparse.ArgumentParser, a: argparse.Namespace, src: Path, text: str,
                 dumps: set[str]) -> tuple[list[Part], bool, list[Output]] | int:
    """The front end, then the rest of the compiler for each module: the
    program (or unit) and the units it uses, whether the program is compiled
    alone (one module, written without the runtime), and the outputs. An exit
    code instead, after --interp or errors."""
    parts: list[Part] = []
    alone = False
    try:
        if src.suffix == ".json":
            from .quadjson import read_module
            m = read_module(json.loads(text))
        else:
            from .driver import front_file, merge
            parts = front_file(src, [Path(d) for d in a.include], full=not a.compile_only)
            alone = a.compile_only or parts[0].is_unit
            parts = parts[:1] if alone else parts
            if parts[0].is_unit and (a.run or a.exe or a.interp):
                ap.error(f"{src} is a unit: compile the program that uses it")
            m = parts[0].module if len(parts) == 1 else merge([p.module for p in parts])
        if a.emit_quad:
            from .quadjson import module_json
            Path(a.emit_quad).write_text(json.dumps(module_json(m)))
        if a.interp:
            return interpret(m)
        opts = Options(a.optimize, a.regalloc, a.k, dumps, a.viz is not None, a.target, a.skip)
        outs = [compile_module(p.module, opts) for p in parts] if parts else [compile_module(m, opts)]
    except CompileError as e:
        for p, msg in e.diags:
            print(f"{e.path or src}:{p}: {msg}", file=sys.stderr)
        return 1
    return parts, alone, outs


def write_assembly(a: argparse.Namespace, src: Path, text: str, parts: list[Part], alone: bool,
                   outs: list[Output]) -> Path:
    """The .s files (each unit's next to the program's), and --viz's page;
    returns the program's .s."""
    out = outs[0]
    asm_path = Path(a.output) if a.output else src.with_suffix(".s")
    asm_path.write_text(out.program if alone else out.asm)
    for p, o in zip(parts[1:], outs[1:]):
        (asm_path.parent / (p.name.lower() + ".s")).write_text(o.program)
    if a.viz:
        from .viz.page import write_page
        assert all(o.trace is not None for o in outs)
        functions = [f for o in outs if o.trace for f in o.trace["functions"]]
        write_page(Path(a.viz), src.name, text, {"functions": functions})
    return asm_path


def write_certificate(a: argparse.Namespace, outs: list[Output]) -> int:
    """--cert and --verify; 0 unless the certificate is rejected."""
    out = outs[0]
    cert_path = Path(a.cert) if a.cert else None
    if a.verify and cert_path is None:
        cert_path = Path(tempfile.mkdtemp()) / "cert.json"
    if cert_path is not None:
        cert_path.write_text(json.dumps({**out.cert, "functions": [f for o in outs for f in o.cert["functions"]]}))
    if a.verify:
        assert cert_path is not None
        return verify(cert_path)
    return 0


def list_passes() -> str:
    """--list-passes: each -O pass's name, level and description, in the order they run."""
    from .passes import passes
    from .pipeline import PIPELINE
    return "".join(f"{p.name:<12}{p.level.value:<8}{p.doc}\n" for steps in PIPELINE for p in passes(steps))


def interpret(m: Q.Module) -> int:
    """--interp: run the module in the Quad interpreter, on this process's input."""
    from .quadinterp import FUEL, Interp, OutOfFuel
    it = Interp(m, sys.stdin.buffer.read(), FUEL)
    try:
        r = it.run()
    except OutOfFuel:
        sys.stdout.buffer.write(bytes(it.rt.out))
        print(f"sable: --interp: stopped after {FUEL} steps", file=sys.stderr)
        return 124
    sys.stdout.buffer.write(r.output)
    if r.fault:     # what the machine code does: SIGSEGV
        print(f"sable: --interp: {r.fault}", file=sys.stderr)
    return r.code


def print_dumps(dumps: set[str], outs: list[Output], stats: bool) -> None:
    """--dump: each stage asked for, for all modules; --stats: what the passes did, on stderr."""
    for s in STAGES:
        if any(s in dumps and s in o.dumps for o in outs):
            print(f"==== {s} ====\n" + "\n\n".join(o.dumps[s] for o in outs if s in o.dumps) + "\n")
    if stats:
        for o in outs:
            for name, st in o.stats.items():
                print(name, " ".join(f"{k}={v}" for k, v in st.items()), file=sys.stderr)


def verify(cert_path: Path) -> int:
    """--verify: check the certificate with the Lean checker; 0 if it is accepted."""
    chk = checker()
    if chk is None:
        print("sable-check not found: build it with 'lake build' in lean/, or set SABLE_CHECK", file=sys.stderr)
        return 2
    p = subprocess.run([str(chk), str(cert_path)], capture_output=True, text=True)
    sys.stderr.write(p.stdout + p.stderr)
    if p.returncode != 0:
        print("certificate REJECTED", file=sys.stderr)
        return 3
    print("certificate accepted", file=sys.stderr)
    return 0


def write_executable(a: argparse.Namespace, tg: Target, exe_path: Path, parts: list[Part],
                     outs: list[Output]) -> int:
    """--exe (and --run): assemble and link, with the toolchain and linking asked for; 0 if it worked."""
    from .asm import AsmError, LinkError
    out = outs[0]
    try:
        if a.target != "riscv64" and a.toolchain == "gnu":
            tg.link_exe([out.asm] + [o.program for o in outs[1:]], exe_path, "gnu")
        elif a.target != "riscv64":
            exe_path.write_bytes(link_units([o.program for o in outs], a.target))
        elif a.dynamic:
            link_dynamic(out.program, exe_path, parts[0].uses if parts else [],
                         [(p.name, o.program, p.uses) for p, o in zip(parts[1:], outs[1:])],
                         a.dynamic_linker, a.rpath)
        elif len(outs) > 1 and a.toolchain == "gnu":
            link_many([out.asm] + [o.program for o in outs[1:]], exe_path)
        elif len(outs) > 1:
            exe_path.write_bytes(link_units([o.program for o in outs]))
        elif a.toolchain == "gnu":
            link(out.asm, exe_path)
        else:
            exe_path.write_bytes(link_own(out.program))
        exe_path.chmod(0o755)
    except (AsmError, LinkError) as e:
        print(f"sable: {e}", file=sys.stderr)
        return 4
    except (subprocess.CalledProcessError, FileNotFoundError) as e:
        print(f"sable: {e}", file=sys.stderr)
        return 4
    return 0


def run_program(target: str, tg: Target, exe_path: Path) -> int:
    """--run: run the executable on this process's input; its exit code."""
    stdin = sys.stdin.buffer.read() if not sys.stdin.isatty() else b""
    try:
        stdout, code = run_exe(exe_path, stdin) if target == "riscv64" else tg.run(exe_path, stdin)
    except subprocess.TimeoutExpired as e:
        # what the program wrote before the limit, then why it stopped
        sys.stdout.buffer.write(e.stdout or b"")
        sys.stdout.flush()
        sys.stderr.buffer.write(e.stderr or b"")
        print(f"sable: the program did not finish in {e.timeout:g} s", file=sys.stderr)
        return 124
    sys.stdout.buffer.write(stdout)
    return code


if __name__ == "__main__":
    sys.exit(main())
