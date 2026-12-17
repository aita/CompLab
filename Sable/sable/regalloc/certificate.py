"""The allocation's result as code over registers, and its certificate for
the Lean checker (doc/08-regalloc.md §10, §12; doc/11-lean.md §3).

The certificate is the code over temps, its liveness, the colouring and the
code over registers, so that the checker can see, without trusting the
allocator, that no two temps that interfere share a register. With the
allocator's input it also sees that the spill code and the
rematerialisation are all that changed.

Entry points: ``apply_colour``, ``certificate``.
"""

from __future__ import annotations

from typing import Any

from .. import assem as R
from ..assem import Instr, LabelI, MoveI, Oper
from ..liveness import liveness, successors


def apply_colour(code: list[Instr], colour: dict[int, int]) -> list[Instr]:
    """``code`` over registers instead of temps; the moves whose ends got one register go."""
    def c(t: int) -> int:
        return colour.get(t, t)

    out: list[Instr] = []
    for i in code:
        if isinstance(i, MoveI):
            if c(i.dst) != c(i.src):
                out.append(MoveI(i.asm, c(i.dst), c(i.src)))
        elif isinstance(i, Oper):
            out.append(Oper(i.asm, [c(t) for t in i.dst], [c(t) for t in i.src], i.jumps, i.slot))
        else:
            out.append(i)
    return out


def certificate(code: list[Instr], colour: dict[int, int], colours: list[int],
                target: str = "riscv64",
                rebuilt: dict[int, tuple[Oper, list[int]]] | None = None,
                given: list[Instr] | None = None, removed: set[int] | None = None,
                classes: list[list[int]] | None = None, phys: int = 32) -> dict[str, Any]:
    """The regalloc certificate. ``given`` is the code the allocator was given
    (IRC's; the naive allocator's certificate has none): with it the checker
    sees that ``code`` is that code with the rematerialisation of ``remat``
    (copies put in, the definitions of the temps ``removed`` taken out) and
    spill code, and nothing else. ``classes``: the colours of each register
    class, when there is more than one (doc/23-real.md §5); ``phys``: the temps
    below it are registers."""
    live = liveness(code)
    assert len(successors(code)) == len(code)
    slots = slot_numbers(code + (given or []))
    remat = remat_json(code, rebuilt or {}, slots)
    cert: dict[str, Any] = {
        "allocatable": [c for cs in classes for c in cs] if classes is not None else colours,
        "instrs": [instr_json(i, slots) for i in code],
        "live_out": [sorted(s) for s in live],
        "color": sorted([t, r] for t, r in colour.items()),
        "result": [instr_json(i, slots) for i in apply_colour(code, colour)],
        # the Lean checker matches each instruction's asm against its defs, uses and
        # jumps with this machine's move, call and caller-saved registers
        "target": target,
    }

    # The optional fields, in the order the checker's JSON has always had them.
    if remat:
        cert["remat"] = remat
    if removed:
        cert["removed"] = sorted(removed)
    if given is not None:
        cert["input"] = [instr_json(i, slots) for i in given]
    if phys != 32:
        cert["physical"] = phys
    if classes is not None:
        cert["classes"] = classes
    return cert


def instr_json(i: Instr, slots: dict[int, int] | None = None) -> dict[str, Any]:
    """One instruction as the certificate writes it (``slots`` renumbers its frame slot)."""
    if isinstance(i, LabelI):
        return {"kind": "label", "label": i.label}
    if isinstance(i, MoveI):
        return {"kind": "move", "asm": i.asm, "defs": [i.dst], "uses": [i.src], "jumps": None}
    j: dict[str, Any] = {"kind": "oper", "asm": i.asm, "defs": list(i.dst), "uses": list(i.src), "jumps": i.jumps}
    if i.slot is not None:          # the frame slot whose offset replaces {off}
        j["slot"] = i.slot if slots is None else slots.setdefault(i.slot, len(slots))
    return j


def slot_numbers(code: list[Instr]) -> dict[int, int]:
    """The certificate numbers the frame slots of a routine 0, 1, ... in the order
    in which ``code`` (the final code, then the input) first names them: only
    which instructions share a slot matters to the checker, and the slots' own
    numbers run on across the modules of a program (Lean's sablec starts them
    again in each)."""
    slots: dict[int, int] = {}
    for i in code:
        if isinstance(i, Oper) and i.slot is not None:
            slots.setdefault(i.slot, len(slots))
    return slots


def remat_json(code: list[Instr], rebuilt: dict[int, tuple[Oper, list[int]]],
               slots: dict[int, int] | None = None) -> list[dict[str, Any]]:
    """The rematerialised temps (doc/08-regalloc.md §12), in the order of their
    numbers: each one's instruction (``def``) and the copies of it that are still
    in ``code`` (a later round removes a copy whose one use was a move it
    rematerialised in turn). Every rematerialised temp is listed, also one that
    has no copy left: the checker lets the allocator remove a definition of the
    input only for a temp of a listed one's chain."""
    defined = {t for i in code for t in R.defs(i)}
    out: list[dict[str, Any]] = []
    for t in sorted(rebuilt):
        c, copies = rebuilt[t]
        left = sorted({x for x in copies if x in defined})
        out.append({"temp": t, "def": instr_json(c, slots), "copies": left})
    return out
