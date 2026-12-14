"""python -m sable.asm a.s [b.s ...] -o a.out — assemble each file, link them."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from . import AsmError, LinkError, assemble, link


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="sable.asm", description="Assemble and link RV64IM assembly into an ELF executable.")
    ap.add_argument("sources", nargs="+")
    ap.add_argument("-o", dest="output", default="a.out")
    ap.add_argument("-e", dest="entry", default="_start", help="entry symbol (default _start)")
    a = ap.parse_args(argv)
    objs = []
    for s in a.sources:
        try:
            objs.append(assemble(Path(s).read_text()))
        except AsmError as e:
            print(f"{s}: {e}", file=sys.stderr)
            return 1
    try:
        exe = link(objs, a.entry)
    except LinkError as e:
        print(f"link: {e}", file=sys.stderr)
        return 1
    out = Path(a.output)
    out.write_bytes(exe)
    out.chmod(0o755)
    return 0


if __name__ == "__main__":
    sys.exit(main())
