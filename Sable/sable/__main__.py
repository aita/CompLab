"""python -m sable prog.pas [-o prog.s] [options]"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

from .compiler import STAGES, Options, checker, compile_module, link, link_own, run_exe
from .source import CompileError


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="sable", description="A Turbo-Pascal-like language to RISC-V (RV64IM).")
    ap.add_argument("source", nargs="?", help="a .pas program, or Quad IR as .json (from --emit-quad)")
    ap.add_argument("-o", dest="output", help="write assembly here (default: next to the source, .s)")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("-O", dest="optimize", action="store_true", default=True, help="SSA optimisations (default)")
    g.add_argument("-O0", dest="optimize", action="store_false", help="no SSA, no optimisation")
    ap.add_argument("--regalloc", choices=["irc", "naive"], default="irc")
    ap.add_argument("--k", type=int, default=25, help="number of registers the allocator may use (9..25)")
    ap.add_argument("--dump", default="", help="comma-separated stages to print: " + ",".join(STAGES))
    ap.add_argument("--stats", action="store_true", help="print what the passes did")
    ap.add_argument("--viz", metavar="HTML", help="write a self-contained page that replays the algorithms")
    ap.add_argument("--cert", metavar="JSON", help="write the certificate for the Lean checker")
    ap.add_argument("--verify", action="store_true", help="check the certificate with the Lean checker")
    ap.add_argument("--run", action="store_true", help="assemble, link and run under qemu-riscv64")
    ap.add_argument("--exe", metavar="FILE", help="write an executable (with Sable's own assembler and linker)")
    ap.add_argument("--toolchain", choices=["sable", "gnu"], default="sable",
                    help="assembler and linker for --run: Sable's own (default) or GNU as/ld")
    ap.add_argument("--interp", action="store_true", help="run the Quad IR in the interpreter instead")
    ap.add_argument("--emit-quad", metavar="JSON", help="write the Quad IR, as lowered, as JSON (lean/QUAD.md)")
    ap.add_argument("--serve", action="store_true", help="serve the visualiser with an editor (source is optional)")
    ap.add_argument("--port", type=int, default=8000)
    a = ap.parse_args(argv)
    if not 9 <= a.k <= 25:
        ap.error("--k must be between 9 and 25: a0..a7 are needed for every call")

    if a.serve:
        from .viz.server import serve
        return serve(Path(a.source) if a.source else None, a.port)
    if a.source is None:
        ap.error("a source file is required")
    src = Path(a.source)
    text = src.read_text()
    dumps = {s for s in a.dump.split(",") if s}
    bad = dumps - set(STAGES)
    if bad:
        ap.error(f"unknown stage(s) {', '.join(sorted(bad))}")
    try:
        from .driver import front
        if src.suffix == ".json":
            from .quadjson import read_module
            m = read_module(json.loads(text))
        else:
            _, m = front(text)
        if a.emit_quad:
            from .quadjson import module_json
            Path(a.emit_quad).write_text(json.dumps(module_json(m)))
        if a.interp:
            from .quadinterp import run
            r = run(m, sys.stdin.buffer.read())
            sys.stdout.buffer.write(r.output)
            return r.code
        out = compile_module(m, Options(a.optimize, a.regalloc, a.k, dumps, a.viz is not None))
    except CompileError as e:
        for p, msg in e.diags:
            print(f"{src}:{p}: {msg}", file=sys.stderr)
        return 1
    for s in STAGES:
        if s in dumps and s in out.dumps:
            print(f"==== {s} ====\n{out.dumps[s]}\n")
    if a.stats:
        for name, st in out.stats.items():
            print(name, " ".join(f"{k}={v}" for k, v in st.items()), file=sys.stderr)
    asm_path = Path(a.output) if a.output else src.with_suffix(".s")
    asm_path.write_text(out.asm)
    if a.viz:
        from .viz.page import write_page
        assert out.trace is not None
        write_page(Path(a.viz), src.name, text, out.trace)
    cert_path = Path(a.cert) if a.cert else None
    if a.verify and cert_path is None:
        cert_path = Path(tempfile.mkdtemp()) / "cert.json"
    if cert_path is not None:
        cert_path.write_text(json.dumps(out.cert))
    if a.verify:
        assert cert_path is not None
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
    exe_path = Path(a.exe) if a.exe else None
    if a.run and exe_path is None:
        exe_path = asm_path.with_suffix("") if asm_path.suffix else asm_path.with_suffix(".exe")
    if exe_path is not None:
        from .asm import AsmError, LinkError
        try:
            if a.toolchain == "gnu":
                link(out.asm, exe_path)
            else:
                exe_path.write_bytes(link_own(out.program))
                exe_path.chmod(0o755)
        except (AsmError, LinkError) as e:
            print(f"sable: {e}", file=sys.stderr)
            return 4
    if a.run:
        assert exe_path is not None
        stdout, code = run_exe(exe_path, sys.stdin.buffer.read() if not sys.stdin.isatty() else b"")
        sys.stdout.buffer.write(stdout)
        return code
    return 0


if __name__ == "__main__":
    sys.exit(main())
