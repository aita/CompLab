"""The whole pipeline, with its options, for the command line and the tests.

    source ─ parse ─ check ─ lower ─► Quad IR
        ─ tidy ─ SSA ─ scalar opts ─ loops ─ scalar opts ─ out of SSA   (-O)
        ─ select ─ IRC (or naive) ─ emit ─► RISC-V assembly

Each stage can be dumped (``--dump``), the decisions of the stages that make
them can be recorded for the visualiser (``--viz``), and the stages that
leave something checkable write it into the certificate (``--cert``).
"""

from __future__ import annotations

import copy
import os
import shutil
import subprocess
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any

from . import assem as R
from . import quad as Q
from .cfg import tidy
from .driver import front
from .emit import emit_module
from .select import select

if TYPE_CHECKING:
    from .asm import Object

STAGES = ["quad", "ssa", "opt", "dessa", "asm", "alloc"]


@dataclass(slots=True)
class Options:
    optimize: bool = True
    regalloc: str = "irc"           # or "naive"
    k: int = 25
    dumps: set[str] = field(default_factory=set)
    trace: bool = False


@dataclass(slots=True)
class Output:
    asm: str                        # the program and the runtime: one file for GNU as and ld
    program: str                    # the program alone, for our assembler and linker
    cert: dict[str, Any]
    dumps: dict[str, str]
    stats: dict[str, dict[str, Any]]
    trace: dict[str, Any] | None = None


def compile_source(text: str, opt: Options) -> Output:
    _, m = front(text)
    return compile_module(m, opt)


def compile_module(m: Q.Module, opt: Options) -> Output:
    dumps: dict[str, list[str]] = {s: [] for s in STAGES}
    stats: dict[str, dict[str, Any]] = {}
    certs: list[dict[str, Any]] = []
    code: dict[str, list[R.Instr]] = {}
    colours: dict[str, dict[int, int]] = {}
    trace: dict[str, Any] | None = {"functions": []} if opt.trace else None

    for f in m.functions:
        st: dict[str, Any] = {}
        cert: dict[str, Any] = {"name": f.name}
        ftrace: dict[str, Any] = {"name": f.name}
        tidy(f)
        if "quad" in dumps:
            dumps["quad"].append(Q.show_function(f))
        if trace is not None:
            ftrace["quad"] = Q.show_function(f)
        if opt.optimize:
            from .pipeline import optimize
            from .ssa.build import build, ssa_cert
            from .ssa.destruct import destruct
            from .ssa.dom import dom_cert, dominators
            d = build(f)
            if trace is not None:
                from .trace import dom_trace
                ftrace["dom"] = dom_trace(f, d)
                ftrace["ssa"] = Q.show_function(f)
            dumps["ssa"].append(Q.show_function(f))
            before = sum(len(b.body) + len(b.phis) for b in f.blocks.values())
            st.update(optimize(f))
            st["quads"] = (before, sum(len(b.body) + len(b.phis) for b in f.blocks.values()))
            dumps["opt"].append(Q.show_function(f))
            if trace is not None:
                ftrace["opt"] = Q.show_function(f)
            d = dominators(f)
            cert["dom"] = dom_cert(f, d)
            cert["ssa"] = ssa_cert(f, d)
            cert["pcopies"] = destruct(f)
            tidy(f)
            dumps["dessa"].append(Q.show_function(f))
        instrs = select(f, [r for r in R.CALLEE if r in R.colours(opt.k)] if opt.regalloc == "irc" else [])
        dumps["asm"].append("\n".join(R.format_instr(i) for i in instrs))
        if opt.regalloc == "naive":
            from . import naive
            code[f.name] = naive.allocate(f, instrs)
            colours[f.name] = {}
            from .regalloc import certificate
            cert["regalloc"] = certificate(code[f.name], {}, R.colours(25))
        else:
            from .regalloc import allocate
            if trace is not None:
                ftrace["select"] = [R.format_instr(i) for i in instrs]
            res = allocate(f, instrs, opt.k, snapshots=opt.trace)
            code[f.name], colours[f.name] = res.code, res.colour
            cert["regalloc"] = res.cert
            st.update(rounds=res.rounds, spilled=len(res.spilled), coalesced=res.coalesced)
            if trace is not None:
                from .trace import regalloc_trace
                ftrace["regalloc"] = regalloc_trace(instrs, res)
        dumps["alloc"].append("\n".join(R.format_instr(i, colours[f.name]) for i in code[f.name]))
        stats[f.name] = st
        certs.append(cert)
        if trace is not None:
            trace["functions"].append(ftrace)
    program = emit_module(m, code, colours, runtime=False)
    from .emit import runtime_source
    asm = program + runtime_source()
    return Output(asm, program, {"version": 1, "functions": certs},
                  {k: "\n\n".join(v) for k, v in dumps.items() if v}, stats, trace)


# --------------------------------------------------------- assembling, running

def toolchain() -> tuple[str, str, str]:
    prefix = os.environ.get("SABLE_CROSS", "riscv64-linux-gnu-")
    run = os.environ.get("SABLE_QEMU", "qemu-riscv64")
    return prefix + "as", prefix + "ld", run


_runtime_object: "Object | None" = None


def link_own(program: str) -> bytes:
    """Our assembler and linker: the program and the runtime as two objects."""
    from .asm import assemble, link as link_objects
    from .emit import runtime_source
    global _runtime_object
    if _runtime_object is None:
        _runtime_object = assemble(runtime_source())
    return link_objects([assemble(program), _runtime_object])


def link(asm: str, exe: Path) -> None:
    """GNU as and ld, on the one file that holds program and runtime."""
    as_, ld, _ = toolchain()
    with tempfile.TemporaryDirectory() as tmp:
        s, o = Path(tmp) / "prog.s", Path(tmp) / "prog.o"
        s.write_text(asm)
        subprocess.run([as_, "-o", str(o), str(s)], check=True)
        # --no-relax: the runtime never sets gp, so the linker must not use it
        subprocess.run([ld, "--no-relax", "-o", str(exe), str(o)], check=True)


def run_exe(exe: Path, stdin: bytes) -> tuple[bytes, int]:
    _, _, qemu = toolchain()
    cmd = [str(exe)] if shutil.which(qemu) is None and os.uname().machine == "riscv64" else [qemu, str(exe)]
    p = subprocess.run(cmd, input=stdin, capture_output=True, timeout=60)
    return p.stdout, p.returncode


def checker() -> Path | None:
    env = os.environ.get("SABLE_CHECK")
    if env:
        return Path(env)
    p = Path(__file__).resolve().parent.parent / "lean" / ".lake" / "build" / "bin" / "sable-check"
    return p if p.exists() else None


def deepcopy_module(m: Q.Module) -> Q.Module:
    return copy.deepcopy(m)
