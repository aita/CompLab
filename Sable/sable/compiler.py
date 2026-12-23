"""The whole pipeline, with its options, for the command line and the tests.

    source ─ parse ─ check ─ lower ─► Quad IR
        ─ tidy ─ SSA ─ scalar opts ─ loops ─ scalar opts ─ out of SSA   (-O)
        ─ select ─ IRC (or naive) ─ peephole ─ scheduling (-O) ─ emit ─► RISC-V assembly

Each stage can be dumped (``--dump``), the decisions of the stages that make
them can be recorded for the visualiser (``--viz``), and the stages that
leave something checkable write it into the certificate (``--cert``).

The book's chapter is doc/00-pipeline.md. Entry points: ``compile_module``
(one module of Quad IR), ``compile_source`` and ``compile_program`` (from
source), and the assembling, linking and running at the end of the file
(``link_own``, ``link_units``, ``link_dynamic``, ``run_exe``).
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from dataclasses import dataclass, field, replace
from pathlib import Path
from collections.abc import Sequence
from typing import TYPE_CHECKING, Any, Literal

from . import assem as R
from . import quad as Q
from .cfg import Snapshot, tidy
from .driver import Part, front, front_file
from .emit import emit_module

if TYPE_CHECKING:
    from .asm import Object
    from .opt.promote import Promotion
    from .passes import Runner
    from .regalloc import Result as AllocResult
    from .target import Tuning

# The stages --dump can print, in the order they run.
STAGES = ["quad", "ssa", "opt", "dessa", "asm", "alloc", "peep", "sched"]

# The register allocators, and the machines (sable/target/). These names are
# also the command line's.
type Allocator = Literal["irc", "naive"]
type TargetName = Literal["riscv64", "aarch64", "x86_64"]


@dataclass(slots=True)
class Options:
    """How to compile: the command line's choices."""
    optimize: bool = True
    regalloc: Allocator = "irc"
    k: int = 25                     # the number of registers the allocator may use
    dumps: set[str] = field(default_factory=set)
    trace: bool = False             # record the trace for --viz
    target: TargetName = "riscv64"
    skip: frozenset[str] = frozenset()  # -O passes to leave out (pipeline.NAMES)


@dataclass(slots=True)
class Output:
    """A compiled module: its assembly, certificate, dumps, statistics and trace."""
    asm: str                        # the program and the runtime: one file for GNU as and ld
    program: str                    # the program alone, for our assembler and linker
    cert: dict[str, Any]
    dumps: dict[str, str]
    stats: dict[str, dict[str, Any]]
    trace: dict[str, Any] | None = None


def compile_source(text: str, opt: Options) -> Output:
    """Compile a program given as text (without units)."""
    _, m = front(text)
    return compile_module(m, opt)


def compile_program(path: Path, opt: Options, include: Sequence[Path] = (),
                    full: bool = True) -> list[tuple[Part, Output]]:
    """A source file with the units it uses (appendix B §1.4): one Output per
    module, the file's own first, then each unit after the units it uses.
    Each is compiled on its own, as ``-c`` would compile it."""
    return [(p, compile_module(p.module, opt)) for p in front_file(path, include, full)]


def compile_module(m: Q.Module, opt: Options) -> Output:
    """Compile one module from Quad IR to assembly, with its dumps, statistics,
    certificate and (with ``opt.trace``) the trace for the visualiser."""
    return ModuleCompiler(m, opt).run()


@dataclass(slots=True)
class _Routine:
    """What the compilation of one routine collects."""
    stats: dict[str, Any]
    cert: dict[str, Any]
    trace: dict[str, Any]
    wrap: int | None = None             # the frame block made by shrink_wrap, if any
    unwrapped: Snapshot | None = None   # the routine before shrink_wrap, to go back to


class ModuleCompiler:
    """compile_module's state: the options, the target, and what the routines'
    compilation collects for the Output."""

    def __init__(self, m: Q.Module, opt: Options) -> None:
        self.m = m
        self.opt = opt
        self.dumps: dict[str, list[str]] = {s: [] for s in STAGES}
        self.stats: dict[str, dict[str, Any]] = {}
        self.certs: list[dict[str, Any]] = []
        self.code: dict[str, list[R.Instr]] = {}
        self.colours: dict[str, dict[int, int]] = {}
        self.trace: dict[str, Any] | None = {"functions": []} if opt.trace else None
        from .target import get as get_target
        self.tg = get_target(opt.target)

        # The callee-saved registers the allocator may use, of both classes.
        if opt.regalloc == "irc":
            self.callee = [r for r in self.tg.callee if r in self.tg.colours(opt.k)]
            self.fcallee = [r for r in self.tg.fcallee if r in self.tg.fcolours(opt.k)]
        else:
            self.callee = []
            self.fcallee = []

    def run(self) -> Output:
        """Compile every routine, then emit the module."""
        m, opt = self.m, self.opt
        self.module_stats: dict[str, Any] = {}     # the module passes' counters, by routine
        self.tune: Tuning | None = None
        self.light = False
        self.promotion: Promotion
        self.runner: Runner
        if opt.optimize:
            self.optimise_module()

        for f in m.functions:
            self.routine(f)

        program = emit_module(m, self.code, self.colours, runtime=False, target=self.tg, light=self.light)
        asm = program + self.tg.runtime_source()
        return Output(asm, program, {"version": 1, "functions": self.certs},
                      {k: "\n\n".join(v) for k, v in self.dumps.items() if v}, self.stats, self.trace)

    def optimise_module(self) -> None:
        """(advanced: -O only) The passes over the whole module before its
        routines are compiled (pipeline.MODULE), the choices of instruction
        selection and the emitter (pipeline.SELECTION), and the facts promotion
        needs (doc/19-promote.md)."""
        from .opt.promote import Promotion
        from .passes import Runner
        from .pipeline import MODULE, SELECTION, Choices
        from .target import Tuning
        m = self.m
        self.runner = Runner(self.opt.skip)
        self.runner.run(MODULE, m, self.module_stats)
        choices = Choices(m)
        self.runner.run(SELECTION, choices, {})
        self.tune = Tuning(rotate=choices.rotate, hoist=choices.hoist, near=choices.near, saved=len(self.callee))
        self.light = choices.light
        self.promotion = Promotion(m)       # module-wide facts, before any routine changes

    def routine(self, f: Q.Function) -> None:
        """Compile one routine: optimise it (at -O), select, allocate, and at -O
        with IRC run the peephole optimiser and the scheduler."""
        opt, tg = self.opt, self.tg
        r = _Routine({}, {"name": f.name}, {"name": f.name})
        tidy(f)
        self.dumps["quad"].append(self.show(f))
        if self.trace is not None:
            r.trace["quad"] = self.show(f)
        if opt.optimize:
            self.optimise(f, r)

        slots = dict(f.slots)
        instrs, res = self.select_and_allocate(f, r, slots)
        self.dumps["asm"].append("\n".join(tg.format_instr(i, None, f.phys) for i in instrs))
        colours = self.colours[f.name]
        self.dumps["alloc"].append("\n".join(tg.format_instr(i, colours, f.phys) for i in self.code[f.name]))
        if opt.optimize and opt.regalloc == "irc":
            assert res is not None
            self.peephole_and_schedule(f, r, res, slots)

        self.stats[f.name] = r.stats
        self.certs.append(r.cert)
        if self.trace is not None:
            self.trace["functions"].append(r.trace)

    def show(self, f: Q.Function) -> str:
        """A routine as its dumps print it, its real constants as reals."""
        return Q.show_function(f, self.m.fsig)

    def optimise(self, f: Q.Function, r: _Routine) -> None:
        """-O: the passes before SSA, SSA, the passes on SSA, out of SSA, and the
        passes after it (pipeline.py)."""
        from .passes import zeros
        from .pipeline import BEFORE_SSA, MODULE, OUT_OF_SSA, SSA, Routine
        from .ssa.build import build, ssa_cert
        from .ssa.destruct import destruct
        from .ssa.dom import dom_cert, dominators
        st = r.stats
        routine = Routine(f, self.promotion, frame=self.opt.regalloc == "irc")
        self.runner.run(BEFORE_SSA, routine, st)
        d = build(f)
        if self.trace is not None:
            from .trace import dom_trace
            r.trace["dom"] = dom_trace(f, d)
            r.trace["ssa"] = self.show(f)
        self.dumps["ssa"].append(self.show(f))

        before = sum(len(b.body) + len(b.phis) for b in f.blocks.values())
        st.update(zeros(MODULE) | self.module_stats.get(f.name, {}))
        self.runner.run(SSA, f, st, after=check_after if os.environ.get("SABLE_CHECK_PASSES") else None)
        st["quads"] = (before, sum(len(b.body) + len(b.phis) for b in f.blocks.values()))
        self.dumps["opt"].append(self.show(f))
        if self.trace is not None:
            r.trace["opt"] = self.show(f)

        d = dominators(f)
        r.cert["dom"] = dom_cert(f, d)
        r.cert["ssa"] = ssa_cert(f, d)
        r.cert["pcopies"] = destruct(f)
        tidy(f)
        self.runner.run(OUT_OF_SSA, routine, st)
        r.wrap, r.unwrapped = routine.wrap, routine.unwrapped
        self.dumps["dessa"].append(self.show(f))

    def select_and_allocate(self, f: Q.Function, r: _Routine,
                            slots: dict[int, Q.Slot]) -> tuple[list[R.Instr], AllocResult | None]:
        """Select instructions and allocate registers; returns the selected
        instructions and, with IRC, the allocator's result.

        Short conditional branches unless the code, allocated, is too long for
        them (RISC-V's reach ±4 KiB): then select again with long ones, and
        allocate again, without the spill slots of the first try. A routine
        shrink-wrapped (-O) whose frameless part, allocated, uses the frame
        after all (a spill) is selected and allocated again as it was before
        shrink_wrap (and peel_entry)."""
        from .cfg import restore
        opt, tg = self.opt, self.tg
        res: AllocResult | None = None
        long_branches = False
        while True:
            ftune = None if self.tune is None else replace(self.tune, wrap=r.wrap)
            callee = self.callee + self.fcallee if f.fregs else self.callee
            instrs = tg.select(f, callee, long_branches, ftune, self.m.fsig)
            if opt.regalloc == "naive":
                self.allocate_naive(f, r, instrs)
            else:
                res = self.allocate_irc(f, r, instrs)

            if r.wrap is not None and not wrap_ok(f, self.code[f.name], tg.fp):
                r.wrap = None             # the routine as it was before shrink_wrap
                assert r.unwrapped is not None
                restore(f, r.unwrapped)
                self.dumps["dessa"][-1] = self.show(f)
            elif long_branches or not tg.out_of_reach(f, self.code[f.name], self.colours[f.name]):
                return instrs, res
            else:
                long_branches = True
            f.slots.clear()
            f.slots.update(slots)

    def allocate_naive(self, f: Q.Function, r: _Routine, instrs: list[R.Instr]) -> None:
        """--regalloc naive: every temp in the frame (naive.py)."""
        from . import naive
        self.code[f.name] = naive.allocate(f, instrs, self.tg)
        self.colours[f.name] = {}
        r.cert["regalloc"] = self.naive_certificate(f)

    def allocate_irc(self, f: Q.Function, r: _Routine, instrs: list[R.Instr]) -> AllocResult:
        """Iterated register coalescing (regalloc/), with its statistics,
        certificate and trace."""
        from .regalloc import allocate
        opt, tg = self.opt, self.tg
        if self.trace is not None:
            r.trace["select"] = [tg.format_instr(i, None, f.phys) for i in instrs]
        res = allocate(f, instrs, opt.k, snapshots=opt.trace, target=tg, tuned=opt.optimize)
        self.code[f.name], self.colours[f.name] = res.code, res.colour
        r.cert["regalloc"] = res.cert
        r.stats.update(rounds=res.rounds, spilled=len(res.spilled), coalesced=res.coalesced)
        if self.trace is not None:
            from .trace import regalloc_trace
            r.trace["regalloc"] = regalloc_trace(instrs, res, tg, f.phys)
        return res

    def naive_certificate(self, f: Q.Function) -> dict[str, Any]:
        """The certificate of the naive allocator's code. With reals in it, the
        registers come in two classes (doc/23-real.md)."""
        from .regalloc import certificate
        tg = self.tg
        code = self.code[f.name]
        uses_fregs = f.fregs and any(32 <= t < 64 or t in f.freal
                                     for i in code for t in (*R.defs(i), *R.uses(i)))
        classes = [tg.colours(tg.kmax), tg.fallocatable] if uses_fregs else None
        return certificate(code, {}, tg.colours(tg.kmax), tg.name, None, classes=classes, phys=f.phys)

    def peephole_and_schedule(self, f: Q.Function, r: _Routine, res: AllocResult,
                              slots: dict[int, Q.Slot]) -> None:
        """The passes over the allocated code (pipeline.AFTER_ALLOCATION: the
        peephole optimiser, then scheduling), each followed by its dump. The
        certificate stays the allocator's: these are not in it (doc/21-backopt.md §19)."""
        from .pipeline import AFTER_ALLOCATION, Code
        tg = self.tg
        colours = self.colours[f.name]
        copies = {t for _, cs in res.rebuilt.values() for t in cs}
        code = Code(self.code[f.name], colours, tg, copies, set(f.slots) - set(slots))

        def dump(name: str, c: Code) -> None:
            self.dumps[DUMP_AFTER[name]].append("\n".join(tg.format_instr(i, colours, f.phys) for i in c.code))

        self.runner.run(AFTER_ALLOCATION, code, r.stats, after=dump)
        self.code[f.name] = code.code
        if self.trace is not None:
            from .regalloc import apply_colour
            allocated = apply_colour(self.code[f.name], colours)
            r.trace["sched"] = [tg.format_instr(i, None, f.phys) for i in allocated]


# The dump stage that shows the code after each pass over allocated code.
DUMP_AFTER = {"peephole": "peep", "sched": "sched"}


def check_after(name: str, f: Q.Function) -> None:
    """With SABLE_CHECK_PASSES set: check that ``f`` is still in strict SSA
    after the pass ``name`` (for writing a new pass)."""
    from .ssa.build import check_ssa
    try:
        check_ssa(f)
    except (AssertionError, KeyError) as e:
        raise AssertionError(f"{f.name}: not in SSA after {name}: {e}") from e


# Assembling, linking and running.

def toolchain() -> tuple[str, str, str]:
    """The GNU assembler, linker and qemu to use; SABLE_CROSS and SABLE_QEMU override them."""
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
        """Write an executable file and remember it."""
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
    """Run a RISC-V executable (under qemu unless the host is RISC-V); its output and exit code."""
    _, _, qemu = toolchain()
    cmd = [str(exe)] if shutil.which(qemu) is None and os.uname().machine == "riscv64" else [qemu, str(exe)]
    p = subprocess.run(cmd, input=stdin, capture_output=True, timeout=60)
    return p.stdout, p.returncode


def checker() -> Path | None:
    """The Lean certificate checker: SABLE_CHECK, or the one built in lean/; None if neither."""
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


# More bytes of machine code than any quad, or any operand of it, ever takes.
QUAD_BYTES = 64

# How far jal reaches: ±1 MiB.
JAL_REACH = 1 << 20


def near_routines(m: Q.Module) -> frozenset[str]:
    """The routines a RISC-V call reaches with ``jal`` (±1 MiB) at -O
    (doc/21-backopt.md §2): this module's own, except those it exports (a
    unit's interface, which a shared library may bind elsewhere), provided the
    module's code is surely shorter than 1 MiB — counted generously, at 64
    bytes for each operand of each quad and 64 for the quad itself."""
    size = sum(QUAD_BYTES * (len(Q.operands(q)) + 1) for f in m.functions
               for b in f.blocks.values() for q in [*b.body, b.term])
    if size >= JAL_REACH:
        return frozenset()
    return frozenset(f.name for f in m.functions if f.name not in m.exports)
