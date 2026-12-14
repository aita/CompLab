"""The pipeline, stage by stage, so that tests and the command line share it."""

from __future__ import annotations

from . import quad as Q
from .lower import lower
from .parser import parse
from .semant import Info, check


def front(text: str) -> tuple[Info, Q.Module]:
    prog = parse(text)
    info = check(prog)
    return info, lower(info)


def back_naive(m: Q.Module) -> str:
    """Every temp in memory: the simplest back end that can be right."""
    from . import naive
    from .cfg import tidy
    from .emit import emit_module
    from .select import select
    code = {}
    for f in m.functions:
        tidy(f)
        code[f.name] = naive.allocate(f, select(f, []))
    return emit_module(m, code, {})


def back_irc(m: Q.Module, k: int = 25) -> str:
    from . import assem as R
    from .cfg import tidy
    from .emit import emit_module
    from .regalloc import allocate
    from .select import select
    code, colours = {}, {}
    for f in m.functions:
        tidy(f)
        r = allocate(f, select(f, [r for r in R.CALLEE if r in R.colours(k)]), k)
        code[f.name], colours[f.name] = r.code, r.colour
    return emit_module(m, code, colours)
