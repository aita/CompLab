"""Random programs built as the command line builds them, with SysReal compiled once.

A program that uses Real comes with SysReal (doc/23-real.md §2), compiled to
its own module. SysReal is the same unit in every compilation (lowered on its
own, with labels of its own), and it is most of the code of a small program
that uses Real: compiled again for every example and configuration, it alone
put such examples past the 5 s deadline of the ``dev`` profile. Here it is
compiled and assembled once per configuration and process (``real_unit``),
and ``warm`` does that before a property runs, outside its examples' deadline.
"""

from __future__ import annotations

import copy
import functools
from collections.abc import Iterable
from pathlib import Path

from sable import driver
from sable import quad as Q
from sable.asm import Object, assemble, link
from sable.compiler import Allocator, Options, Output, TargetName, compile_module, runtime_object
from sable.driver import Part, front_file
from sable.semant import REAL_UNIT


def parts_of(src: str, tmp: Path) -> list[Part]:
    """The program in ``src`` checked and lowered as the command line does: its
    module, then SysReal's if it uses Real (and no other unit)."""
    pas = tmp / "gen.pas"
    pas.write_text(src)
    parts = front_file(pas, [])
    assert [q.name for q in parts[1:]] in ([], [REAL_UNIT])
    return parts


def merged(parts: list[Part]) -> Q.Module:
    """One module of all the parts, for the interpreter."""
    return driver.merge([q.module for q in parts])


@functools.cache
def _real_unit(target: TargetName, optimize: bool, regalloc: Allocator, k: int) -> tuple[Output, Object]:
    part = driver.real_unit(driver.Units())
    out = compile_module(part.module, Options(optimize=optimize, regalloc=regalloc, k=k, target=target))
    return out, assemble(out.program, target)


def real_unit(opt: Options) -> tuple[Output, Object]:
    """SysReal compiled and assembled with ``opt`` (its dumps and trace aside)."""
    return _real_unit(opt.target, opt.optimize, opt.regalloc, opt.k)


def warm(opts: Iterable[Options]) -> None:
    """Compile SysReal for each of ``opts`` now, before the examples are timed."""
    for opt in opts:
        real_unit(opt)


def compile_parts(parts: list[Part], opt: Options) -> list[Output]:
    """The program's module compiled with ``opt``, and SysReal's from the cache."""
    out = compile_module(copy.deepcopy(parts[0].module), opt)   # compiling changes the module
    return [out] + [real_unit(opt)[0] for _ in parts[1:]]


def executable(parts: list[Part], opt: Options, exe: Path) -> None:
    """An executable of the parts by Sable's assembler and linker: each module
    assembled on its own (SysReal's object from the cache), then the runtime."""
    t = opt.target
    objs = [assemble(compile_parts(parts[:1], opt)[0].program, t)] + [real_unit(opt)[1] for _ in parts[1:]]
    exe.write_bytes(link(objs + [runtime_object("crt0.s", t), runtime_object("rt.s", t)]))
    exe.chmod(0o755)
