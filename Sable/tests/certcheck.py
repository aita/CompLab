"""The regalloc checks of the Lean checker, again in Python, for the tests."""

from __future__ import annotations

from typing import Any


def check_regalloc(c: dict[str, Any]) -> None:
    ins = c["instrs"]
    where: dict[str, int] = {}
    for k, i in enumerate(ins):
        if i["kind"] == "label":
            where.setdefault(i["label"], k)
    colour: dict[int, int] = {t: r for t, r in c["color"]}
    phys: int = c.get("physical", 32)   # 64 with the floating-point registers (doc/23-real.md)
    assert phys in (32, 64), "physical is 32 or 64"
    assert all(0 < r < phys for r in c["allocatable"]), "allocatable contains zero or a non-physical register"
    if "classes" in c:
        # the register classes: the integer registers below 32, the floating-point ones above
        cl = c["classes"]
        assert len(cl) == 2 and [r for k in cl for r in k] == c["allocatable"], "classes are not the allocatable"
        assert all(r < 32 for r in cl[0]) and all(r >= 32 for r in cl[1]), "a class mixes register files"

    def col(t: int) -> int:
        if t < phys:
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
    check_remat(c)


# The machine tables of the Lean checker (archOf in lean/SableProof/Coloring.lean):
# the register move, the call mnemonics and the caller-saved registers; then the
# floating-point registers' move and caller-saved registers (temps 32..63).
ARCH: dict[str, tuple[str, tuple[str, ...], list[int], str, list[int]]] = {
    "riscv64": ("mv `d0, `s0", ("call ", "jal ", "jalr "), [5, 6, 7, 28, 29, 30, 10, 11, 12, 13, 14, 15, 16, 17],
                "fmv.d `d0, `s0", [32 + r for r in [0, 1, 2, 3, 4, 5, 6, 7, 28, 29, 30, 31] + list(range(10, 18))]),
    "aarch64": ("mov `d0, `s0", ("bl ", "blr "), [9, 10, 11, 12, 13, 14, 15, 16, 19, 1, 2, 3, 4, 5, 6, 7, 8],
                "fmov `d0, `s0", [32 + r for r in list(range(16, 32)) + list(range(8))]),
    "x86_64": ("mov `d0, `s0", ("call ",), [1, 8, 7, 3, 2, 9, 10, 11, 12],
               "movapd `d0, `s0", [32 + r for r in range(16)]),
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
    move, calls, caller, fmove, fcaller = ARCH[c.get("target", "riscv64")]
    phys = c.get("physical", 32)
    clobber = [r for r in caller + fcaller if r in c["allocatable"]]
    colour = {t: r for t, r in c["color"]}

    def col(t: int) -> int:
        return t if t < phys else colour.get(t, t)
    for k, i in enumerate(c["instrs"]):
        if i["kind"] == "label":
            continue
        d, u = i.get("defs", []), i.get("uses", [])
        assert 0 not in d, f"instr {k} defines x0"
        if i["kind"] == "move":
            # each register class has its move, between two of its registers
            if i["asm"] == move:
                assert col(d[0]) < 32 and col(u[0]) < 32, f"instr {k}: '{move}' of a floating-point register"
            else:
                assert i["asm"] == fmove, f"instr {k}: a move must be '{move}' or '{fmove}'"
                assert 32 <= col(d[0]) < 64 and 32 <= col(u[0]) < 64, f"instr {k}: '{fmove}' of an integer register"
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
        assert all(t < phys for t in live_in), "a virtual temp is live on entry"


# The rematerialisation table of the Lean checker (rematArchOf in lean/SableProof/Remat.lean):
# the frame pointer, and the shapes of an instruction that reads nothing ("plain") or
# fp alone ("frame"). A shape is a list of pieces, and then the pieces that may repeat
# after it: a literal, "int" (an optional '-' and digits), "sym" (name characters),
# or ("opt", s): optionally s and an int. A slot is part of the asm (" @slot N").
LSL = ("opt", ", lsl #")
Shape = tuple[list[Any], list[Any]]
REMAT: dict[str, tuple[int, list[Shape], list[Shape]]] = {
    "riscv64": (8, [(["li `d0, ", "int"], []), (["la `d0, ", "sym"], []),
                    (["li t6, ", "int", "\n    fmv.d.x `d0, t6"], [])],
                [(["addi `d0, `s0, ", "int"], []), (["addi `d0, `s0, {off} @slot ", "int"], [])]),
    "aarch64": (30, [(["mov `d0, #", "int"], []),
                     (["movz `d0, #", "int", LSL], ["\n    movk `d0, #", "int", LSL]),
                     (["movn `d0, #", "int", LSL], ["\n    movk `d0, #", "int", LSL]),
                     (["adrp `d0, ", "sym", "\n    add `d0, `d0, :lo12:", "sym"], []),
                     (["adrp x16, ", "sym", "\n    ldr `d0, [x16, :lo12:", "sym", "]"], [])],
                [(["add `d0, `s0, #", "int"], []), (["add `d0, `s0, {off} @slot ", "int"], [])]),
    "x86_64": (6, [(["xor `d0.d, `d0.d"], []), (["mov `d0, ", "int"], []), (["mov `d0.d, ", "int"], []),
                   (["movabs `d0, ", "int"], []), (["lea `d0, [rip + ", "sym", "]"], []),
                   (["xorpd `d0, `d0"], []), (["movsd `d0, qword ptr [rip + ", "sym", "]"], [])],
               [(["lea `d0, [`s0]"], []), (["lea `d0, [`s0{off}] @slot ", "int"], [])]),
}


def cert_asm(i: dict[str, Any]) -> str:
    """The asm the Lean checker reads: with the slot, if any (Cert.lean)."""
    asm: str = i["asm"]
    return asm + (f" @slot {i['slot']}" if i.get("slot") is not None else "")


def _int(s: str) -> str | None:
    t = s[1:] if s.startswith("-") else s
    n = len(t) - len(t.lstrip("0123456789"))
    return None if n == 0 else t[n:]


def _pieces(ps: list[Any], s: str) -> str | None:
    for p in ps:
        if p == "int":
            r = _int(s)
        elif p == "sym":
            n = 0
            while n < len(s) and (s[n].isascii() and s[n].isalnum() or s[n] in "_.$"):
                n += 1
            r = s[n:] if n else None
        elif isinstance(p, tuple):
            r = _int(s[len(p[1]):]) if s.startswith(p[1]) else s
        else:
            r = s[len(p):] if s.startswith(p) else None
        if r is None:
            return None
        s = r
    return s


def shape_ok(shape: Shape, asm: str) -> bool:
    first, more = shape
    rest = _pieces(first, asm)
    while rest:
        nxt = _pieces(more, rest) if more else None
        if nxt is None or len(nxt) >= len(rest):
            return False
        rest = nxt
    return rest == ""


def check_remat(c: dict[str, Any]) -> None:
    """The Lean checker's rematerialisation checks (doc/08-regalloc.md §12)."""
    if not c.get("remat"):
        return
    fp, plain, frame = REMAT[c.get("target", "riscv64")]
    ins = c["instrs"]
    temps = {t for i in ins if i["kind"] != "label" for t in i["defs"] + i["uses"]}
    defined = {t for i in ins if i["kind"] != "label" for t in i["defs"]}
    for r in c["remat"]:
        o = r["def"]
        assert o["kind"] == "oper" and o.get("jumps") is None and len(o["defs"]) == 1, f"remat %{r['temp']}: not one def"
        u = o.get("uses", [])
        asm = cert_asm(o)
        assert (u == [] and any(shape_ok(s, asm) for s in plain)) or \
            (u == [fp] and any(shape_ok(s, asm) for s in frame)), f"remat %{r['temp']}: {asm!r} is not rematerialisable"
        assert r["temp"] not in temps, f"remat %{r['temp']} still occurs"
        assert not set(u) & defined, f"remat %{r['temp']}: an operand is redefined"
        for x in r["copies"]:
            dpos = [k for k, i in enumerate(ins) if i["kind"] != "label" and x in i["defs"]]
            upos = [k for k, i in enumerate(ins) if i["kind"] != "label" and x in i["uses"]]
            assert dpos and len(upos) == 1, f"remat copy %{x}: not defined, or not used once"
            for k in dpos:
                i = ins[k]
                assert k < upos[0] and i["kind"] == "oper" and i.get("jumps") is None and i["defs"] == [x] \
                    and i.get("uses", []) == u and cert_asm(i) == asm, f"remat copy %{x} differs from its original"
            assert all(ins[k]["kind"] != "label" for k in range(dpos[0] + 1, upos[0] + 1)), \
                f"remat copy %{x}: a label between the copy and its use"
