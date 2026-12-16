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
    check_input(c)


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


# The register classes of the places in an asm (operandClasses in Coloring.lean): for
# each machine and mnemonic, the class of each register position, left to right and
# outside an address ("i" integer, "f" floating-point, "a" either); past the string,
# and for a mnemonic not listed, integer.
CLASSES: dict[str, dict[str, str]] = {
    "riscv64": {**dict.fromkeys(["fadd.d", "fsub.d", "fmul.d", "fdiv.d", "fsgnj.d", "fsgnjn.d", "fsgnjx.d",
                                 "fsqrt.d", "fneg.d", "fabs.d", "fmv.d", "fld", "fsd"], "fff"),
                **dict.fromkeys(["feq.d", "flt.d", "fle.d"], "iff"),
                **dict.fromkeys(["fcvt.d.l", "fmv.d.x"], "fi"), **dict.fromkeys(["fcvt.l.d", "fmv.x.d"], "if")},
    "aarch64": {**dict.fromkeys(["fadd", "fsub", "fmul", "fdiv", "fneg", "fabs", "fsqrt", "fcmp"], "fff"),
                "scvtf": "fi", "fcvtzs": "if", **dict.fromkeys(["fmov", "ldr", "str", "ldur", "stur"], "aa")},
    "x86_64": {**dict.fromkeys(["addsd", "subsd", "mulsd", "divsd", "sqrtsd", "cmpeqsd", "cmpltsd", "cmplesd",
                                "movsd", "movapd", "xorpd", "andpd"], "ff"),
               "cvtsi2sd": "fi", "cvttsd2si": "if", "movq": "aa"},
}


# Mnemonics whose two "a" positions still need a floating-point register in at least
# one of them (Coloring.lean's needsFloat): there is no ``fmov x9, x9``.
NEEDS_FLOAT = {"aarch64": {"fmov"}, "x86_64": {"movq"}}


def places(target: str, asm: str) -> list[tuple[bool, int, str]]:
    """(a definition?, index, class) of each `dK and `sK of an asm, line by line
    (Coloring.lean's ``placesOf``): inside [...] or (...) an address, so integer."""
    return [p for ln in asm.split("\n") for p in places_line(target, ln)]


def places_line(target: str, ln: str) -> list[tuple[bool, int, str]]:
    """The places of one line (Coloring.lean's ``placesLine``)."""
    out = []
    ln = ln.lstrip()
    mnemonic, _, rest = ln.partition(" ")
    cls = CLASSES[target].get(mnemonic, "")
    depth = n = 0
    for k, ch in enumerate(rest):
        if ch == "`" and rest[k + 1:k + 2] in ("d", "s"):
            digits = ""
            for c in rest[k + 2:]:
                if not c.isdigit():
                    break
                digits += c
            out.append((rest[k + 1] == "d", int(digits or "0"), cls[n] if depth == 0 and n < len(cls) else "i"))
            n += depth == 0
        elif ch in "[(":
            depth += 1
        elif ch in "])":
            depth = max(depth - 1, 0)
    return out


def in_class(cl: str, r: int) -> bool:
    """Whether register r is of the class: the integer registers below 32, the others 32..63."""
    return r < 32 if cl == "i" else 32 <= r < 64 if cl == "f" else True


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
        for is_def, n, cl in places(c.get("target", "riscv64"), asm):
            ops = d if is_def else u
            r = col(ops[n]) if n < len(ops) else 0
            assert in_class(cl, r), f"instr {k}: {asm!r} has register {r} where its class is {cl}"
        target = c.get("target", "riscv64")
        for ln in asm.split("\n"):
            if ln.lstrip().partition(" ")[0] in NEEDS_FLOAT.get(target, set()):
                regs = [col((d if is_def else u)[n]) if n < len(d if is_def else u) else 0
                        for is_def, n, cl in places_line(target, ln) if cl == "a"]
                assert any(in_class("f", r) for r in regs), f"instr {k}: {ln.strip()!r} without a floating-point register"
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
# ("opt", s): optionally s and an int, "pool": a label of the literal pool
# (__sable_real_ and 16 hex digits, the value's bits), or ("same", s): a pool label,
# s, and the same label again. A slot is part of the asm (" @slot N").
LSL = ("opt", ", lsl #")
Shape = tuple[list[Any], list[Any]]
REMAT: dict[str, tuple[int, list[Shape], list[Shape]]] = {
    "riscv64": (8, [(["li `d0, ", "int"], []), (["la `d0, ", "sym"], []),
                    (["li t6, ", "int", "\n    fmv.d.x `d0, t6"], []),
                    (["la t6, ", "pool", "\n    fld `d0, 0(t6)"], [])],
                [(["addi `d0, `s0, ", "int"], []), (["addi `d0, `s0, {off} @slot ", "int"], [])]),
    "aarch64": (30, [(["mov `d0, #", "int"], []),
                     (["movz `d0, #", "int", LSL], ["\n    movk `d0, #", "int", LSL]),
                     (["movn `d0, #", "int", LSL], ["\n    movk `d0, #", "int", LSL]),
                     (["adrp `d0, ", "sym", "\n    add `d0, `d0, :lo12:", "sym"], []),
                     (["adrp x16, ", ("same", "\n    ldr `d0, [x16, :lo12:"), "]"], [])],
                [(["add `d0, `s0, #", "int"], []), (["add `d0, `s0, {off} @slot ", "int"], [])]),
    "x86_64": (6, [(["xor `d0.d, `d0.d"], []), (["mov `d0, ", "int"], []), (["mov `d0.d, ", "int"], []),
                   (["movabs `d0, ", "int"], []), (["lea `d0, [rip + ", "sym", "]"], []),
                   (["xorpd `d0, `d0"], []), (["movsd `d0, qword ptr [rip + ", "pool", "]"], [])],
               [(["lea `d0, [`s0]"], []), (["lea `d0, [`s0{off}] @slot ", "int"], [])]),
}


# The spill code of each machine (Target.spill_load and spill_store; spillLoad and
# spillStores in rematArchOf): fp, the loads and the stores (integer, then real).
SPILL: dict[str, tuple[int, list[str], list[str]]] = {
    "riscv64": (8, ["ld `d0, {off}(`s0)", "fld `d0, {off}(`s0)"],
                ["sd `s0, {off}(`s1)", "fsd `s0, {off}(`s1)"]),
    "aarch64": (30, ["ldr `d0, [`s0, {off}]"], ["str `s0, [`s1, {off}]"]),
    "x86_64": (6, ["mov `d0, qword ptr [`s0{off}]", "movsd `d0, qword ptr [`s0{off}]"],
               ["mov qword ptr [`s1{off}], `s0", "movsd qword ptr [`s1{off}], `s0"]),
}


def cert_asm(i: dict[str, Any]) -> str:
    """The asm the Lean checker reads: with the slot, if any (Cert.lean)."""
    asm: str = i["asm"]
    return asm + (f" @slot {i['slot']}" if i.get("slot") is not None else "")


def _int(s: str) -> str | None:
    t = s[1:] if s.startswith("-") else s
    n = len(t) - len(t.lstrip("0123456789"))
    return None if n == 0 else t[n:]


def _sym_char(ch: str) -> bool:
    return ch.isascii() and ch.isalnum() or ch in "_.$"


POOL = "__sable_real_"


def _pool(s: str) -> str | None:
    """The rest after a label of the literal pool (Remat.lean's ``matchPool``)."""
    h = s[len(POOL):len(POOL) + 16]
    rest = s[len(POOL) + 16:]
    ok = s.startswith(POOL) and len(h) == 16 and all(ch in "0123456789abcdef" for ch in h)
    return rest if ok and not (rest and _sym_char(rest[0])) else None


def _pieces(ps: list[Any], s: str) -> str | None:
    for p in ps:
        if p == "int":
            r = _int(s)
        elif p == "sym":
            n = 0
            while n < len(s) and _sym_char(s[n]):
                n += 1
            r = s[n:] if n else None
        elif p == "pool":
            r = _pool(s)
        elif isinstance(p, tuple) and p[0] == "same":
            r = _pool(s)
            label = s[:len(s) - len(r)] if r is not None else ""
            r = r[len(p[1]) + len(label):] if r is not None and r.startswith(p[1] + label) else None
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


def remat_chain(q: list[dict[str, Any]], t: int) -> list[int]:
    """The temps whose value the input's ``t`` may be: ``t`` and, again and again,
    the source of a move that defines one of them (Remat.lean's ``rematChain``)."""
    cs = [t]
    changed = True
    while changed:
        changed = False
        for i in q:
            if i["kind"] == "move" and i["defs"][0] in cs and i["uses"][0] not in cs:
                cs.append(i["uses"][0])
                changed = True
    return cs


def origin_ok(q: list[dict[str, Any]], cs: list[int], o: dict[str, Any]) -> bool:
    """Every definition in the input of a temp of the chain ``cs`` is a move from
    the chain or the original instruction ``o`` (but for its destination), the
    first temp of the chain has one, and so does one temp of the chain by ``o``."""
    root = False
    for i in q:
        if i["kind"] == "label" or not set(i["defs"]) & set(cs):
            continue
        if i["kind"] == "move":
            assert i["uses"][0] in cs
            continue
        if not (len(i["defs"]) == 1 and i.get("jumps") is None and cert_asm(i) == cert_asm(o)
                and i["uses"] == o["uses"]):
            return False
        root = True
    first = any(i["kind"] != "label" and cs[0] in i["defs"] for i in q)
    # every temp of the chain is virtual: a move from an argument or callee-saved
    # register (a value at entry) is not a definition by the original
    return root and first and all(t >= 32 for t in cs)


def check_input(c: dict[str, Any]) -> None:
    """The rematerialisation against the code the allocator was given (``input``,
    doc/08-regalloc.md §12): each listed temp's definitions there are its original
    (through moves), and ``instrs`` is ``input`` with only this: the definitions
    of the temps ``removed`` (of the chains) taken out, listed copies and spill
    code (the machine's spill load or store, at a slot ``input`` does not name) put in, and operands renamed to a copy of the
    operand's chain or to a new temp that spill code loads or stores."""
    rs = c.get("remat", [])
    if "input" not in c:
        # only the naive allocator's certificate has no input, and it names no virtual temp
        assert not rs and not c.get("removed"), "rematerialisation without input"
        assert all(t < c.get("physical", 32) for i in c["instrs"] if i["kind"] != "label" for t in i["defs"] + i["uses"]), \
            "certificate without input names a virtual temp"
        return
    fp, load, store = SPILL[c.get("target", "riscv64")]
    q, p = c["input"], c["instrs"]
    qtemps = {t for i in q if i["kind"] != "label" for t in i["defs"] + i["uses"]}
    qslots = {i["slot"] for i in q if i.get("slot") is not None}
    chains = [remat_chain(q, r["temp"]) for r in rs]
    owner: dict[int, int] = {}
    for k, r in enumerate(rs):
        for x in r["copies"]:
            owner.setdefault(x, k)
    for r, cs in zip(rs, chains):
        assert origin_ok(q, cs, r["def"]), f"remat %{r['temp']}: not defined in input by its original"
        assert not set(r["def"]["uses"]) & {t for i in q if i["kind"] != "label" for t in i["defs"]}, \
            f"remat %{r['temp']}: an operand is redefined in input"
        assert not set(r["copies"]) & qtemps, f"remat %{r['temp']}: a copy is a temp of input"
    gone = set(c.get("removed", []))
    assert gone <= {t for cs in chains for t in cs}, "a removed temp is not in a rematerialised temp's chain"
    assert not gone & {t for i in p if i["kind"] != "label" for t in i["defs"] + i["uses"]}, \
        "a removed temp still occurs"

    def new_temp(t: int) -> bool:
        return t >= 32 and t not in qtemps and t not in owner

    def spill_code(i: dict[str, Any]) -> bool:
        """The machine's spill load (fp to a new temp) or store (a new temp to fp)
        at a slot ``input`` does not name, and nothing else."""
        if i["kind"] != "oper" or i.get("jumps") is not None or i.get("slot") is None or i["slot"] in qslots:
            return False
        if i["asm"] in load:
            return len(i["defs"]) == 1 and i["uses"] == [fp] and new_temp(i["defs"][0])
        if i["asm"] in store:
            return i["defs"] == [] and len(i["uses"]) == 2 and i["uses"][1] == fp and new_temp(i["uses"][0])
        return False

    spill = {t for i in p if spill_code(i) for t in i["defs"] + i["uses"] if t >= 32}

    def new(t: int) -> bool:
        return new_temp(t) and t in spill

    def put_in(i: dict[str, Any]) -> bool:
        return spill_code(i) or (i["kind"] == "oper" and any(x in owner for x in i["defs"]))

    def removable(i: dict[str, Any]) -> bool:
        return i["kind"] != "label" and len(i["defs"]) == 1 and i["defs"][0] in gone

    def same(i: dict[str, Any], j: dict[str, Any]) -> bool:
        if i["kind"] != j["kind"]:
            return False
        if i["kind"] == "label":
            return bool(i["label"] == j["label"])
        if cert_asm(i) != cert_asm(j) or i.get("jumps") != j.get("jumps") \
                or len(i["defs"]) != len(j["defs"]) or len(i["uses"]) != len(j["uses"]):
            return False
        return all(d == e or new(e) for d, e in zip(i["defs"], j["defs"])) and \
            all(u == v or new(v) or (v in owner and u in chains[owner[v]]) for u, v in zip(i["uses"], j["uses"]))

    a = b = 0
    while a < len(q) or b < len(p):
        if b < len(p) and put_in(p[b]):
            b += 1
        elif a < len(q) and removable(q[a]):
            a += 1
        elif a < len(q) and b < len(p) and same(q[a], p[b]):
            a += 1
            b += 1
        else:
            raise AssertionError(f"instrs is not input with rematerialisation and spill code (input {a}, instrs {b})")
