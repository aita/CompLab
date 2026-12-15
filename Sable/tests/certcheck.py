"""The regalloc checks of the Lean checker, again in Python, for the tests."""

from __future__ import annotations

from typing import Any


def check_regalloc(c: dict[str, Any]) -> None:
    ins = c["instrs"]
    where = {}
    for k, i in enumerate(ins):
        if i["kind"] == "label":
            where.setdefault(i["label"], k)
    colour = {t: r for t, r in c["color"]}

    def col(t: int) -> int:
        if t < 32:
            return t
        assert t in colour, f"%{t} has no colour"
        assert colour[t] in c["allocatable"]
        return colour[t]

    live_out = [set(x) for x in c["live_out"]]
    assert len(live_out) == len(ins)
    for k, i in enumerate(ins):
        d = set(i.get("defs", [])) if i["kind"] != "label" else set()
        u = set(i.get("uses", [])) if i["kind"] != "label" else set()
        if i["kind"] == "oper" and i["jumps"] is not None:
            succ = [where[j] for j in i["jumps"]]
        else:
            succ = [k + 1] if k + 1 < len(ins) else []
        for s in succ:
            j = ins[s]
            ds = set(j.get("defs", [])) if j["kind"] != "label" else set()
            us = set(j.get("uses", [])) if j["kind"] != "label" else set()
            assert us | (live_out[s] - ds) <= live_out[k], f"live_out not a post-fixpoint at {k}"
        for x in d:
            for y in live_out[k]:
                if y == x or (i["kind"] == "move" and y in u):
                    continue
                assert col(x) != col(y), f"%{x} and %{y} interfere at {k} but share a colour"
        for t in d | u:
            col(t)
    check_metadata(c)


# The machine tables of the Lean checker (archOf in lean/SableProof/Coloring.lean):
# the register move, the call mnemonics and the caller-saved registers.
ARCH: dict[str, tuple[str, tuple[str, ...], list[int]]] = {
    "riscv64": ("mv `d0, `s0", ("call ", "jal ", "jalr "), [5, 6, 7, 28, 29, 30, 10, 11, 12, 13, 14, 15, 16, 17]),
    "aarch64": ("mov `d0, `s0", ("bl ", "blr "), [9, 10, 11, 12, 13, 14, 15, 16, 19, 1, 2, 3, 4, 5, 6, 7, 8]),
    "x86_64": ("mov `d0, `s0", ("call ",), [1, 8, 7, 3, 2, 9, 10, 11, 12]),
}


def asm_labels(asm: str) -> list[str]:
    """The `.L` labels in an asm string that do not sit in the middle of a name."""
    def name_char(ch: str) -> bool:
        return ch.isalnum() or ch in "_.$"
    out = []
    prev = " "
    k = 0
    # One scan over the original string (not split on ".L"): a label such as
    # .LP.Lookup.B3 holds a second ".L" after a name character, which must not cut it.
    while k < len(asm):
        if asm.startswith(".L", k) and not name_char(prev):
            n = k + 2
            while n < len(asm) and name_char(asm[n]):
                n += 1
            out.append(asm[k:n])
            prev = "L"
            k += 2
            continue
        prev = asm[k]
        k += 1
    return out


def check_metadata(c: dict[str, Any]) -> None:
    """The Lean checker's metadata checks: asm against defs, uses, jumps and kind."""
    move, calls, caller = ARCH[c.get("target", "riscv64")]
    clobber = [r for r in caller if r in c["allocatable"]]
    for k, i in enumerate(c["instrs"]):
        if i["kind"] == "label":
            continue
        d, u = i.get("defs", []), i.get("uses", [])
        assert 0 not in d, f"instr {k} defines x0"
        if i["kind"] == "move":
            assert i["asm"] == move, f"instr {k}: a move must be '{move}'"
            continue
        asm = i["asm"]
        for piece in asm.split("`")[1:]:
            digits = ""
            for ch in piece[1:]:
                if not ch.isdigit():
                    break
                digits += ch
            assert piece[:1] in ("d", "s") and digits, f"instr {k}: bad placeholder in {asm!r}"
            assert int(digits) < len(d if piece[0] == "d" else u), f"instr {k}: placeholder out of range in {asm!r}"
        # a call, unless to the runtime's error exits, which never return
        if any(ln.lstrip().startswith(p) and not ln.lstrip()[len(p):].lstrip().startswith("__rt_error")
               for ln in asm.split("\n") for p in calls):
            assert set(clobber) <= set(d), f"instr {k}: a call must define every caller-saved register"
        for lab in asm_labels(asm):
            assert lab in (i.get("jumps") or []), f"instr {k}: {lab} is not in jumps"
    if c["instrs"]:
        i0 = c["instrs"][0]
        d0 = i0.get("defs", []) if i0["kind"] != "label" else []
        u0 = i0.get("uses", []) if i0["kind"] != "label" else []
        live_in = set(u0) | (set(c["live_out"][0]) - set(d0))
        assert all(t < 32 for t in live_in), "a virtual temp is live on entry"
