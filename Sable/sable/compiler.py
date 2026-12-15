"""The whole pipeline, with its options, for the command line and the tests.

    source ─ parse ─ check ─ lower ─► Quad IR
        ─ tidy ─ SSA ─ scalar opts ─ loops ─ scalar opts ─ out of SSA   (-O)
        ─ select ─ IRC (or naive) ─ peephole ─ scheduling (-O) ─ emit ─► RISC-V assembly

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
from dataclasses import dataclass, field, replace
from pathlib import Path
from collections.abc import Sequence
from typing import TYPE_CHECKING, Any

from . import assem as R
from . import quad as Q
from .cfg import tidy
from .driver import Part, front, front_file
from .emit import emit_module
from .select import select

if TYPE_CHECKING:
    from .asm import Object

STAGES = ["quad", "ssa", "opt", "dessa", "asm", "alloc", "peep", "sched"]


@dataclass(slots=True)
class Options:
    optimize: bool = True
    regalloc: str = "irc"           # or "naive"
    k: int = 25
    dumps: set[str] = field(default_factory=set)
    trace: bool = False
    target: str = "riscv64"         # or "aarch64", "x86_64" (sable/target/)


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


def compile_program(path: Path, opt: Options, include: Sequence[Path] = (),
                    full: bool = True) -> list[tuple[Part, Output]]:
    """A source file with the units it uses (appendix B §1.4): one Output per
    module, the file's own first, then each unit after the units it uses.
    Each is compiled on its own, as ``-c`` would compile it."""
    return [(p, compile_module(p.module, opt)) for p in front_file(path, include, full)]


def compile_module(m: Q.Module, opt: Options) -> Output:
    dumps: dict[str, list[str]] = {s: [] for s in STAGES}
    stats: dict[str, dict[str, Any]] = {}
    certs: list[dict[str, Any]] = []
    code: dict[str, list[R.Instr]] = {}
    colours: dict[str, dict[int, int]] = {}
    trace: dict[str, Any] | None = {"functions": []} if opt.trace else None
    from .target import get as get_target
    tg = get_target(opt.target)
    from .target import Tuning
    callee = [r for r in tg.callee if r in tg.colours(opt.k)] if opt.regalloc == "irc" else []
    fcallee = [r for r in tg.fcallee if r in tg.fcolours(opt.k)] if opt.regalloc == "irc" else []
    calls: dict[str, tuple[int, int]] = {}
    places: dict[str, int] = {}
    if opt.optimize:            # in-place updates, tail recursion and inlining (doc/21-backopt.md §5, §6, §8)
        from .opt.inline import inline_module
        from .opt.inplace import inplace_module
        places = inplace_module(m)
        for f in m.functions:
            tidy(f)
        calls = inline_module(m)
    tune = Tuning(near=near_routines(m), saved=len(callee)) if opt.optimize else None
    if opt.optimize:            # module-wide facts, before any routine changes (doc/19-promote.md)
        from .opt.promote import Promotion
        promotion = Promotion(m)

    for f in m.functions:
        wrap: int | None = None
        st: dict[str, Any] = {}
        cert: dict[str, Any] = {"name": f.name}
        ftrace: dict[str, Any] = {"name": f.name}
        tidy(f)
        if "quad" in dumps:
            dumps["quad"].append(Q.show_function(f, m.fsig))
        if trace is not None:
            ftrace["quad"] = Q.show_function(f, m.fsig)
        if opt.optimize:
            from .pipeline import optimize
            from .ssa.build import build, ssa_cert
            from .ssa.destruct import destruct
            from .ssa.dom import dom_cert, dominators
            promotion.rewrite(f)
            d = build(f)
            if trace is not None:
                from .trace import dom_trace
                ftrace["dom"] = dom_trace(f, d)
                ftrace["ssa"] = Q.show_function(f, m.fsig)
            dumps["ssa"].append(Q.show_function(f, m.fsig))
            before = sum(len(b.body) + len(b.phis) for b in f.blocks.values())
            st["inplace"] = places[f.name]
            st["tail"], st["inlined"] = calls[f.name]
            st.update(optimize(f))
            st["quads"] = (before, sum(len(b.body) + len(b.phis) for b in f.blocks.values()))
            dumps["opt"].append(Q.show_function(f, m.fsig))
            if trace is not None:
                ftrace["opt"] = Q.show_function(f, m.fsig)
            d = dominators(f)
            cert["dom"] = dom_cert(f, d)
            cert["ssa"] = ssa_cert(f, d)
            cert["pcopies"] = destruct(f)
            tidy(f)
            from .ssa.destruct import merge_latch_copies
            st["merged"] = merge_latch_copies(f)
            if opt.regalloc == "irc":
                from .cfg import restore, shrink_wrap, snapshot
                unwrapped = snapshot(f)
                wrap = shrink_wrap(f)
                if wrap is None:
                    restore(f, unwrapped)       # what peel_entry did, if it led nowhere
            dumps["dessa"].append(Q.show_function(f, m.fsig))
        slots = dict(f.slots)
        # Short conditional branches unless the code, allocated, is too long for
        # them (RISC-V's reach ±4 KiB): then select again with long ones, and
        # allocate again, without the spill slots of the first try. A routine
        # shrink-wrapped (-O) whose frameless part, allocated, uses the frame
        # after all (a spill) is selected and allocated again as it was before
        # shrink_wrap (and peel_entry).
        long_branches = False
        while True:
            ftune = None if tune is None else replace(tune, wrap=wrap)
            instrs = tg.select(f, callee + fcallee if f.fregs else callee, long_branches, ftune, m.fsig)
            if opt.regalloc == "naive":
                from . import naive
                code[f.name] = naive.allocate(f, instrs, tg)
                colours[f.name] = {}
                from .regalloc import certificate
                real = f.fregs and any(32 <= t < 64 or t in f.freal for i in code[f.name]
                                       for t in (*R.defs(i), *R.uses(i)))
                cert["regalloc"] = certificate(code[f.name], {}, tg.colours(tg.kmax), tg.name, None,
                                               classes=[tg.colours(tg.kmax), tg.fallocatable] if real else None,
                                               phys=f.phys)
            else:
                from .regalloc import allocate
                if trace is not None:
                    ftrace["select"] = [tg.format_instr(i, None, f.phys) for i in instrs]
                res = allocate(f, instrs, opt.k, snapshots=opt.trace, target=tg, tuned=opt.optimize)
                code[f.name], colours[f.name] = res.code, res.colour
                cert["regalloc"] = res.cert
                st.update(rounds=res.rounds, spilled=len(res.spilled), coalesced=res.coalesced)
                if trace is not None:
                    from .trace import regalloc_trace
                    ftrace["regalloc"] = regalloc_trace(instrs, res, tg, f.phys)
            if wrap is not None and not wrap_ok(f, code[f.name], tg.fp):
                wrap = None             # the routine as it was before shrink_wrap
                restore(f, unwrapped)
                dumps["dessa"][-1] = Q.show_function(f, m.fsig)
            elif long_branches or not tg.out_of_reach(f, code[f.name], colours[f.name]):
                break
            else:
                long_branches = True
            f.slots.clear()
            f.slots.update(slots)
        dumps["asm"].append("\n".join(tg.format_instr(i, None, f.phys) for i in instrs))
        dumps["alloc"].append("\n".join(tg.format_instr(i, colours[f.name], f.phys) for i in code[f.name]))
        if opt.optimize and opt.regalloc == "irc":
            # the peephole optimiser, then scheduling, over the allocated code. The
            # certificate stays the allocator's: these two are not in it (doc/21-backopt.md §19)
            from .peephole import peephole
            from .sched import schedule
            copies = {t for _, cs in res.rebuilt.values() for t in cs}
            spills = set(f.slots) - set(slots)
            code[f.name], st["peephole"] = peephole(code[f.name], colours[f.name], tg, copies, spills)
            dumps["peep"].append("\n".join(tg.format_instr(i, colours[f.name], f.phys) for i in code[f.name]))
            code[f.name], st["scheduled"] = schedule(code[f.name], tg, colours[f.name])
            dumps["sched"].append("\n".join(tg.format_instr(i, colours[f.name], f.phys) for i in code[f.name]))
            if trace is not None:
                from .regalloc import apply_colour
                ftrace["sched"] = [tg.format_instr(i, None, f.phys) for i in apply_colour(code[f.name], colours[f.name])]
        stats[f.name] = st
        certs.append(cert)
        if trace is not None:
            trace["functions"].append(ftrace)
    program = emit_module(m, code, colours, runtime=False, target=tg, light=opt.optimize)
    asm = program + tg.runtime_source()
    return Output(asm, program, {"version": 1, "functions": certs},
                  {k: "\n\n".join(v) for k, v in dumps.items() if v}, stats, trace)


# --------------------------------------------------------- assembling, running

def toolchain() -> tuple[str, str, str]:
    prefix = os.environ.get("SABLE_CROSS", "riscv64-linux-gnu-")
    run = os.environ.get("SABLE_QEMU", "qemu-riscv64")
    return prefix + "as", prefix + "ld", run


_runtime_objects: "dict[tuple[str, str], Object]" = {}
_runtime_libs: dict[str, bytes] = {}


def runtime_object(name: str, target: str = "riscv64") -> "Object":
    """``runtime/<name>`` (crt0.s, rt.s, ldsable.s; ``runtime/<target>/`` for AArch64
    and x86-64), assembled once per process."""
    from .asm import assemble
    if (target, name) not in _runtime_objects:
        from .target import get
        _runtime_objects[target, name] = assemble(get(target).runtime_source(name), target)
    return _runtime_objects[target, name]


def link_own(program: str, target: str = "riscv64") -> bytes:
    """Our assembler and linker: the program, crt0.s and rt.s as three objects."""
    return link_units([program], target)


def shared_runtime(name: str) -> bytes:
    """libsablert.so (from rt.s) or ld-sable.so (from ldsable.s), linked once per process."""
    from .asm import link as link_objects
    from .asm.dynamic import Dynamic
    if name not in _runtime_libs:
        if name == "libsablert.so":
            dyn = Dynamic(shared=True, soname=name)
            _runtime_libs[name] = link_objects([runtime_object("rt.s")], dyn=dyn)
        else:
            assert name == "ld-sable.so"
            dyn = Dynamic(shared=True, soname=name, runpath=[])     # needs nothing
            _runtime_libs[name] = link_objects([runtime_object("ldsable.s")], dyn=dyn)
    return _runtime_libs[name]


def link_dynamic(program: str, exe: Path, uses: Sequence[str] = (),
                 units: Sequence[tuple[str, str, Sequence[str]]] = (),
                 interp: str | None = None, rpath: Sequence[str] = ()) -> list[Path]:
    """Our assembler and linker, dynamically (appendix B §2). ``units`` are
    (name, assembly, the units it uses), each after the units it uses; the
    program uses ``uses``. Writes into exe's directory: exe, libsablert.so,
    lib<unit>.so for each unit, and ld-sable.so unless ``interp`` names
    another loader. Without ``interp``, PT_INTERP is the absolute path of that
    ld-sable.so. Returns the files written."""
    from .asm import LinkError, assemble, link as link_objects
    from .asm.dynamic import Dynamic, SharedLib, read_shared
    for name, _, _ in units:      # libsablert.so is the run-time library's
        if name.lower() == "sablert":
            raise LinkError(f"unit {name} would be libsablert.so, the run-time library: rename the unit")
    out = exe.parent
    written: list[Path] = []

    def write(path: Path, data: bytes) -> None:
        path.write_bytes(data)
        path.chmod(0o755)
        written.append(path)
    rt_bytes = shared_runtime("libsablert.so")
    write(out / "libsablert.so", rt_bytes)
    rt = read_shared(rt_bytes, "libsablert.so")
    runpath = ["$ORIGIN", *rpath]
    libs: dict[str, SharedLib] = {}
    for name, asm, used in units:
        soname = f"lib{name.lower()}.so"
        dyn = Dynamic(shared=True, needed=[libs[u.lower()] for u in used] + [rt], runpath=runpath, soname=soname)
        data = link_objects([assemble(asm)], dyn=dyn)
        write(out / soname, data)
        libs[name.lower()] = read_shared(data, soname)
    loader = out / "ld-sable.so"
    if interp is None or Path(interp).resolve() == loader.resolve():
        write(loader, shared_runtime("ld-sable.so"))
    dyn = Dynamic(needed=[libs[u.lower()] for u in uses] + [rt], runpath=runpath,
                  interp=interp or str(loader.resolve()))
    write(exe, link_objects([assemble(program), runtime_object("crt0.s")], dyn=dyn))
    return written


def link_units(programs: list[str], target: str = "riscv64") -> bytes:
    """Our assembler and linker, statically: each module (the program and its
    units, without the runtime) assembled on its own, then crt0.s and rt.s."""
    from .asm import assemble, link as link_objects
    return link_objects([assemble(p, target) for p in programs]
                        + [runtime_object("crt0.s", target), runtime_object("rt.s", target)])


def link_many(asms: list[str], exe: Path) -> None:
    """GNU as on each file, ld on the objects (the first file holds the runtime)."""
    as_, ld, _ = toolchain()
    with tempfile.TemporaryDirectory() as tmp:
        objs = []
        for k, asm in enumerate(asms):
            s, o = Path(tmp) / f"m{k}.s", Path(tmp) / f"m{k}.o"
            s.write_text(asm)
            subprocess.run([as_, "-o", str(o), str(s)], check=True)
            objs.append(str(o))
        subprocess.run([ld, "--no-relax", "-o", str(exe), *objs], check=True)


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


def wrap_ok(f: Q.Function, code: list[R.Instr], fp: int) -> bool:
    """Whether nothing before the frame label of a shrink-wrapped routine uses
    the frame (cfg.shrink_wrap): no frame pointer, no slot."""
    from .cfg import frame_label
    for i in code:
        if isinstance(i, R.LabelI):
            if i.label == frame_label(f):
                return True
        elif isinstance(i, R.MoveI):
            if fp in (i.src, i.dst):
                return False
        elif i.slot is not None or fp in i.src or fp in i.dst:
            return False
    return True


def near_routines(m: Q.Module) -> frozenset[str]:
    """The routines a RISC-V call reaches with ``jal`` (±1 MiB) at -O
    (doc/21-backopt.md §2): this module's own, except those it exports (a
    unit's interface, which a shared library may bind elsewhere), provided the
    module's code is surely shorter than 1 MiB — counted generously, at 64
    bytes for each operand of each quad and 64 for the quad itself."""
    size = sum(64 * (len(Q.operands(q)) + 1) for f in m.functions
               for b in f.blocks.values() for q in [*b.body, b.term])
    if size >= 1 << 20:
        return frozenset()
    return frozenset(f.name for f in m.functions if f.name not in m.exports)


def deepcopy_module(m: Q.Module) -> Q.Module:
    return copy.deepcopy(m)
