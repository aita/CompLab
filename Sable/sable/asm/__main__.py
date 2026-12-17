"""python -m sable.asm a.s [b.s ...] [lib.so ...] -o a.out — assemble each file, link them.

``--target`` is riscv64 (the default), aarch64 or x86_64. ``--dynamic`` links an
executable that ld-sable.so loads, ``--shared`` a shared library; the ``.so``
files named are the libraries it needs (DT_NEEDED, in that order). The book's
chapters are doc/13-asm.md §1 and doc/15-dynlink.md §1.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from . import MACHINES, AsmError, LinkError, assemble, link
from .dynamic import DEFAULT_INTERP, Dynamic, read_shared


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="sable.asm", description="Assemble and link RV64IM, AArch64 or x86-64 "
                                 "assembly into an ELF file.")
    ap.add_argument("sources", nargs="+", help=".s files to assemble; .so files to link against")
    ap.add_argument("-o", dest="output", default="a.out")
    ap.add_argument("--target", choices=list(MACHINES), default="riscv64",
                    help="the machine (default riscv64; --dynamic and --shared are riscv64 only)")
    ap.add_argument("-e", dest="entry", default="_start", help="entry symbol (default _start)")
    kind = ap.add_mutually_exclusive_group()
    kind.add_argument("--dynamic", action="store_true", help="a dynamically linked executable")
    kind.add_argument("--shared", action="store_true", help="a shared library (ET_DYN)")
    ap.add_argument("--dynamic-linker", metavar="PATH", default=DEFAULT_INTERP,
                    help=f"PT_INTERP of a dynamic executable (default {DEFAULT_INTERP})")
    ap.add_argument("-rpath", dest="rpath", action="append", default=[], metavar="DIR",
                    help="add DIR to DT_RUNPATH (after $ORIGIN)")
    ap.add_argument("--no-origin", action="store_true", help="leave $ORIGIN out of DT_RUNPATH")
    ap.add_argument("--soname", help="DT_SONAME of a shared library (default: the output's file name)")
    a = ap.parse_args(argv)
    objs = []
    libs = []
    for s in a.sources:
        try:
            if s.endswith(".so"):
                libs.append(read_shared(Path(s).read_bytes(), s))
            else:
                objs.append(assemble(Path(s).read_text(), a.target))
        except AsmError as e:
            print(f"{s}: {e}", file=sys.stderr)
            return 1
        except LinkError as e:
            print(f"link: {e}", file=sys.stderr)
            return 1
    dyn = None
    if (a.dynamic or a.shared) and a.target != "riscv64":
        ap.error("--dynamic and --shared are riscv64 only")
    if a.dynamic or a.shared:
        dyn = Dynamic(shared=a.shared, needed=libs, interp=a.dynamic_linker,
                      runpath=([] if a.no_origin else ["$ORIGIN"]) + a.rpath,
                      soname=a.soname or Path(a.output).name)
    elif libs:
        ap.error("a .so can only be linked with --dynamic or --shared")
    try:
        exe = link(objs, a.entry, dyn)
    except LinkError as e:
        print(f"link: {e}", file=sys.stderr)
        return 1
    out = Path(a.output)
    out.write_bytes(exe)
    out.chmod(0o755)
    return 0


if __name__ == "__main__":
    sys.exit(main())
