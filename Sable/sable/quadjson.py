"""Quad IR as JSON: the boundary between the Python and the Lean compilers (doc/17-sablec.md).

Entry points: ``module_json`` (for --emit-quad) and ``read_module`` (a .json
source).

Either front end can feed either back end through this format, so each half
of the Lean compiler can be tested against the Python half it replaces.
The format is described in ``lean/QUAD.md``.

Operands are a temp (a JSON integer) or ``{"imm": v}``.
"""

from __future__ import annotations

from typing import Any, cast

from . import quad as Q
from .quad import Imm, Op, Operand

# Each operator by its printed name, which is also its name in JSON.
OPS = {o.value: o for o in Op}


def opnd(o: Operand) -> Any:
    """An operand as JSON: a temp is a number, an immediate {"imm": v}."""
    return {"imm": o.value} if isinstance(o, Imm) else o


def quad_json(q: Q.Quad | Q.Term) -> dict[str, Any]:
    """An instruction as a JSON object; "k" says which kind it is."""
    match q:
        case Q.Bin(dst=d, op=op, a=a, b=b):
            return {"k": "bin", "dst": d, "op": op.value, "a": opnd(a), "b": opnd(b)}
        case Q.Copy(dst=d, src=s):
            return {"k": "copy", "dst": d, "src": opnd(s)}
        case Q.Load(dst=d, base=b, off=o, width=w):
            return {"k": "load", "dst": d, "base": b, "off": o, "width": w}
        case Q.Store(base=b, off=o, src=s, width=w):
            return {"k": "store", "base": b, "off": o, "src": opnd(s), "width": w}
        case Q.FrameAddr(dst=d, slot=s, base=b):
            return {"k": "frameaddr", "dst": d, "slot": s, "base": b}
        case Q.Addr(dst=d, sym=s):
            return {"k": "addr", "dst": d, "sym": s}
        case Q.Call(dst=d, fn=fn, args=args, link=lk):
            return {"k": "call", "dst": d, "fn": fn, "args": [opnd(a) for a in args],
                    "link": None if lk is None else opnd(lk)}
        case Q.Check(code=c, rel=r, a=a, b=b):
            return {"k": "check", "code": c, "rel": r.value, "a": opnd(a), "b": opnd(b)}
        case Q.Phi(dst=d, args=args):
            return {"k": "phi", "dst": d, "args": [[p, opnd(v)] for p, v in args.items()]}
        case Q.Branch(rel=r, a=a, b=b, then=t, else_=e):
            return {"k": "branch", "rel": r.value, "a": opnd(a), "b": opnd(b), "then": t, "else": e}
        case Q.Jump(target=t):
            return {"k": "jump", "target": t}
        case Q.Ret(value=v):
            return {"k": "ret", "value": None if v is None else opnd(v)}
    raise AssertionError(q)


def module_json(m: Q.Module) -> dict[str, Any]:
    """A whole module as JSON (version 1 of the format).

    With reals (doc/23-real.md), "fsig" lists the routines with real
    arguments or results, and a function's "fregs" says that its temps
    32..63 are floating-point registers; both are absent when unused."""
    sig = {"fsig": fsig_json(m.fsig)} if m.fsig else {}
    return {
        "version": 1,
        "main": m.main,
        "data": [{"label": d.label, "size": d.size, "align": d.align,
                  "init": None if d.init is None else list(d.init), "readonly": d.readonly} for d in m.data],
        "functions": [{
            "name": f.name, "params": f.params, "link": f.link, "entry": f.entry,
            "next_temp": f.next_temp, "next_block": f.next_block,
            **({"fregs": True} if f.fregs else {}),
            "slots": [[sid, s.size, s.align, s.name] for sid, s in f.slots.items()],
            "blocks": [{"id": b.id, "phis": [quad_json(p) for p in b.phis],
                        "body": [quad_json(q) for q in b.body], "term": quad_json(b.term)}
                       for b in f.blocks.values()],
        } for f in m.functions],
    } | sig


def fsig_json(fsig: dict[str, Q.FSig]) -> dict[str, list[Any]]:
    """The floating-point signatures, by routine name in order: which
    arguments are reals, and whether the result is one."""
    return {k: [list(args), result] for k, (args, result) in sorted(fsig.items())}


# Reading the format back. Malformed input raises KeyError, ValueError or TypeError.

def read_opnd(j: Any) -> Operand:
    """An operand from JSON."""
    if isinstance(j, int):
        return j
    return Imm(Q.signed(int(j["imm"])))     # 64 bits, as every immediate


def width(j: Any) -> Q.Width:
    """A memory width from JSON: 1 or 8."""
    if j not in (1, 8):
        raise ValueError(f"width {j}")
    return cast(Q.Width, j)


def read_quad(j: dict[str, Any]) -> Q.Quad | Q.Term:
    """An instruction from JSON."""
    k = j["k"]
    o = read_opnd
    if k == "bin":
        return Q.Bin(j["dst"], OPS[j["op"]], o(j["a"]), o(j["b"]))
    if k == "copy":
        return Q.Copy(j["dst"], o(j["src"]))
    if k == "load":
        return Q.Load(j["dst"], j["base"], Q.signed(int(j["off"])), width(j["width"]))
    if k == "store":
        return Q.Store(j["base"], Q.signed(int(j["off"])), o(j["src"]), width(j["width"]))
    if k == "frameaddr":
        return Q.FrameAddr(j["dst"], j["slot"], j["base"])
    if k == "addr":
        return Q.Addr(j["dst"], j["sym"])
    if k == "call":
        return Q.Call(j["dst"], j["fn"], [o(a) for a in j["args"]], None if j["link"] is None else o(j["link"]))
    if k == "check":
        return Q.Check(j["code"], OPS[j["rel"]], o(j["a"]), o(j["b"]))
    if k == "phi":
        return Q.Phi(j["dst"], {p: o(v) for p, v in j["args"]})
    if k == "branch":
        return Q.Branch(OPS[j["rel"]], o(j["a"]), o(j["b"]), j["then"], j["else"])
    if k == "jump":
        return Q.Jump(j["target"])
    if k == "ret":
        return Q.Ret(None if j["value"] is None else o(j["value"]))
    raise ValueError(f"unknown quad kind {k}")


def read_module(j: dict[str, Any]) -> Q.Module:
    """A module from JSON."""
    if j.get("version") != 1:
        raise ValueError("Quad JSON version must be 1")

    data = [Q.Data(d["label"], d["size"], d["align"], None if d["init"] is None else bytes(d["init"]),
                   d.get("readonly", False)) for d in j["data"]]

    fs: list[Q.Function] = []
    for fj in j["functions"]:
        blocks: dict[int, Q.Block] = {}
        for bj in fj["blocks"]:
            phis = [read_quad(p) for p in bj["phis"]]
            body = [read_quad(q) for q in bj["body"]]
            term = read_quad(bj["term"])
            assert all(isinstance(p, Q.Phi) for p in phis)
            assert isinstance(term, (Q.Branch, Q.Jump, Q.Ret))
            blocks[bj["id"]] = Q.Block(bj["id"], cast(list[Q.Phi], phis), cast(list[Q.Quad], body), term)
        slots = {sid: Q.Slot(size, align, name) for sid, size, align, name in fj["slots"]}
        fs.append(Q.Function(fj["name"], fj["params"], fj["link"], fj["entry"], blocks, slots,
                             fj["next_temp"], fj["next_block"], fregs=bool(fj.get("fregs", False))))

    fsig = {k: (tuple(bool(x) for x in args), bool(result))
            for k, (args, result) in j.get("fsig", {}).items()}
    return Q.Module(fs, data, j["main"], fsig=fsig)
